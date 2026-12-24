// SPDX-License-Identifier: GPL-3.0-or-later

package smartswitch

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
	model "github.com/steer-org/steer/go/internal/intent"
)

type mockDialer struct {
	wan           WANInfo
	allowLoopback bool
	dialOverride  func(ctx context.Context, network, address string) (net.Conn, error)
}

func (m mockDialer) allowLoopbackProbe() bool { return m.allowLoopback }

func (m mockDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if m.dialOverride != nil {
		return m.dialOverride(ctx, network, address)
	}
	return (&net.Dialer{}).DialContext(ctx, network, address)
}

func (m mockDialer) WANInfo() WANInfo {
	return m.wan
}

func startMockDNS(t *testing.T, handler func(w dns.ResponseWriter, r *dns.Msg)) (string, int) {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &dns.Server{PacketConn: pc, Handler: dns.HandlerFunc(handler)}
	go func() { _ = srv.ActivateAndServe() }()
	t.Cleanup(func() { _ = srv.Shutdown() })
	addr := pc.LocalAddr().(*net.UDPAddr)
	return addr.IP.String(), addr.Port
}

func TestValidateStarlarkScript(t *testing.T) {
	valid := `def select(ctx):
    return "direct"
`
	if err := ValidateStarlarkScript(valid); err != nil {
		t.Fatalf("expected valid script, got %v", err)
	}
	for _, tc := range []struct {
		name, src string
	}{
		{"empty", "   "},
		{"missing-select", "x = 1\n"},
		{"syntax-error", "def select(ctx):\n  return ("},
		{"load-forbidden", "load(\"foo.star\", \"bar\")\ndef select(ctx):\n    return \"direct\"\n"},
		{"no-params", "def select():\n    return \"direct\"\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := ValidateStarlarkScript(tc.src); err == nil {
				t.Fatalf("expected error for %s", tc.name)
			}
		})
	}
}

func TestProbeDNSAndRules(t *testing.T) {
	dnsHost, dnsPort := startMockDNS(t, func(w dns.ResponseWriter, r *dns.Msg) {
		m := new(dns.Msg)
		m.SetReply(r)
		q := r.Question[0]
		switch {
		case strings.EqualFold(q.Name, "router.home.arpa.") && q.Qtype == dns.TypeA:
			m.Answer = append(m.Answer, &dns.A{
				Hdr: dns.RR_Header{Name: q.Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60},
				A:   net.ParseIP("192.168.1.100"),
			})
		case strings.EqualFold(q.Name, "probe.home.arpa.") && q.Qtype == dns.TypeTXT:
			m.Answer = append(m.Answer, &dns.TXT{
				Hdr: dns.RR_Header{Name: q.Name, Rrtype: dns.TypeTXT, Class: dns.ClassINET, Ttl: 60},
				Txt: []string{"home-lan-token-42"},
			})
		case strings.EqualFold(q.Name, "cname-only.home.arpa.") && q.Qtype == dns.TypeA:
			m.Answer = append(m.Answer, &dns.CNAME{
				Hdr:    dns.RR_Header{Name: q.Name, Rrtype: dns.TypeCNAME, Class: dns.ClassINET, Ttl: 60},
				Target: "dangling.home.arpa.",
			})
		default:
			m.Rcode = dns.RcodeNameError
		}
		_ = w.WriteMsg(m)
	})

	// Production dialer (allowLoopback=false) must reject 127.0.0.1 and hostnames.
	prod := mockDialer{allowLoopback: false}
	if res := ProbeDNS(context.Background(), prod, "127.0.0.1", dnsPort, "router.home.arpa", "A", time.Second); res.OK || res.Error == "" {
		t.Fatalf("expected loopback rejection, got %+v", res)
	}
	if res := ProbeHTTP(context.Background(), prod, "https://router.home.arpa/", "", false, time.Second); res.OK || res.Error == "" {
		t.Fatalf("expected hostname rejection, got %+v", res)
	}

	d := mockDialer{
		allowLoopback: true,
		wan:           WANInfo{Interface: "en0", IPs: []string{"192.168.1.42"}, CIDRs: []string{"192.168.1.0/24"}},
	}

	// Dangling CNAME without A record must NOT count as OK.
	if res := ProbeDNS(context.Background(), d, dnsHost, dnsPort, "cname-only.home.arpa", "A", time.Second); res.OK {
		t.Fatalf("expected CNAME-only reply not to be OK: %+v", res)
	}

	cfg := model.SelectorAuto{
		Route:    "home",
		Mode:     "rules",
		Fallback: "wg_home",
		Rules: []model.SelectorAutoRule{{
			Name:   "家庭路由器 DNS",
			Target: "direct",
			Probes: []model.SelectorAutoProbe{
				{Kind: "dns", Server: dnsHost, Port: dnsPort, Domain: "router.home.arpa", ExpectIPs: []string{"192.168.1.100"}},
				{Kind: "dns", Server: dnsHost, Port: dnsPort, Domain: "probe.home.arpa", QType: "TXT", ExpectText: []string{"home-lan-token-42"}},
				{Kind: "subnet", CIDRs: []string{"192.168.1.0/24"}},
			},
		}},
	}
	res := Evaluate(context.Background(), d, []string{"direct", "wg_home"}, cfg)
	if res.Target != "direct" || res.UsedFallback || res.MatchedRule != "家庭路由器 DNS" {
		t.Fatalf("expected direct match, got %+v", res)
	}

	// Mismatched TXT token must fall back.
	cfg.Rules[0].Probes[1].ExpectText = []string{"other-token"}
	res = Evaluate(context.Background(), d, []string{"direct", "wg_home"}, cfg)
	if res.Target != "wg_home" || !res.UsedFallback {
		t.Fatalf("expected fallback on mismatched TXT, got %+v", res)
	}

	// Negate flips a non-matching subnet check into a match.
	negCfg := model.SelectorAuto{
		Route:    "home",
		Mode:     "rules",
		Fallback: "direct",
		Rules: []model.SelectorAutoRule{{
			Name:   "非家庭网段",
			Target: "wg_home",
			Probes: []model.SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"10.77.0.0/24"}, Negate: true}},
		}},
	}
	res = Evaluate(context.Background(), d, []string{"direct", "wg_home"}, negCfg)
	if res.Target != "wg_home" || res.UsedFallback {
		t.Fatalf("expected negated probe match, got %+v", res)
	}
}

func TestProbeTCPAndHTTPSFingerprint(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Router", "home-openwrt")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	}))
	defer srv.Close()

	sum := sha256.Sum256(srv.Certificate().Raw)
	fp := hex.EncodeToString(sum[:])

	host, portStr, _ := net.SplitHostPort(srv.Listener.Addr().String())
	port, _ := strconv.Atoi(portStr)

	d := mockDialer{allowLoopback: true}
	if res := ProbeTCP(context.Background(), d, host, port, time.Second); !res.OK {
		t.Fatalf("expected TCP reachable: %+v", res)
	}
	if res := ProbeHTTP(context.Background(), d, srv.URL, fp, false, time.Second); !res.OK || res.CertSHA256 != fp || res.Headers["x-router"] != "home-openwrt" {
		t.Fatalf("expected TLS fingerprint match, got %+v", res)
	}
	wrongFP := strings.Repeat("0", 64)
	if res := ProbeHTTP(context.Background(), d, srv.URL, wrongFP, true, time.Second); res.OK || res.Error == "" {
		t.Fatalf("expected TLS fingerprint mismatch failure, got %+v", res)
	}
}

func TestEvaluateStarlarkScriptAndSandbox(t *testing.T) {
	dnsHost, dnsPort := startMockDNS(t, func(w dns.ResponseWriter, r *dns.Msg) {
		m := new(dns.Msg)
		m.SetReply(r)
		q := r.Question[0]
		m.Answer = append(m.Answer, &dns.A{
			Hdr: dns.RR_Header{Name: q.Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60},
			A:   net.ParseIP("10.88.0.1"),
		})
		_ = w.WriteMsg(m)
	})
	d := mockDialer{allowLoopback: true, wan: WANInfo{Interface: "en0", IPs: []string{"10.88.0.5"}, CIDRs: []string{"10.88.0.0/24"}}}
	members := []string{"direct", "wg_home"}

	script := `def select(ctx):
    if ctx.in_subnet("10.88.0.0/24"):
        res = ctx.dns("` + net.JoinHostPort(dnsHost, strconv.Itoa(dnsPort)) + `", "router.home")
        if res.ok and "10.88.0.1" in res.ips:
            print("hit home router")
            return "direct"
    return "wg_home"
`
	res := Evaluate(context.Background(), d, members, model.SelectorAuto{
		Route:    "home",
		Mode:     "script",
		Fallback: "wg_home",
		Script:   script,
	})
	if res.Target != "direct" || res.Error != "" || res.Detail != "hit home router" {
		t.Fatalf("unexpected script result: %+v", res)
	}

	// Unknown member falls back safely with error.
	badMember := Evaluate(context.Background(), d, members, model.SelectorAuto{
		Route:    "home",
		Mode:     "script",
		Fallback: "wg_home",
		Script:   "def select(ctx):\n    return \"other\"\n",
	})
	if badMember.Target != "wg_home" || !badMember.UsedFallback || badMember.Error == "" {
		t.Fatalf("expected safe fallback on unknown target: %+v", badMember)
	}

	// Step limit prevents runaway computation.
	stepLimit := Evaluate(context.Background(), d, members, model.SelectorAuto{
		Route:    "home",
		Mode:     "script",
		Fallback: "wg_home",
		Script: `def select(ctx):
    total = 0
    for i in range(100000):
        total += i
    return "direct"
`,
	})
	if stepLimit.Target != "wg_home" || !stepLimit.UsedFallback || stepLimit.Error == "" {
		t.Fatalf("expected step limit error and fallback: %+v", stepLimit)
	}

	// Network call budget prevents flooding LAN.
	callFlood := Evaluate(context.Background(), d, members, model.SelectorAuto{
		Route:    "home",
		Mode:     "script",
		Fallback: "wg_home",
		Script: `def select(ctx):
    for i in range(20):
        ctx.dns("` + net.JoinHostPort(dnsHost, strconv.Itoa(dnsPort)) + `", "router.home")
    return "direct"
`,
	})
	if callFlood.Target != "wg_home" || !callFlood.UsedFallback || callFlood.Error == "" {
		t.Fatalf("expected call budget error and fallback: %+v", callFlood)
	}
}

func TestControllerStopAbortsBlockedDNSReadQuickly(t *testing.T) {
	// Blackhole UDP socket that never responds to any query.
	blackhole, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer blackhole.Close()
	addr := blackhole.LocalAddr().(*net.UDPAddr)

	spec := GroupSpec{
		Members: []string{"direct", "wg_home"},
		Config: model.SelectorAuto{
			Route:           "home",
			Mode:            "rules",
			Fallback:        "wg_home",
			IntervalSeconds: 60,
			Rules: []model.SelectorAutoRule{{
				Name:   "SlowDNS",
				Target: "direct",
				Probes: []model.SelectorAutoProbe{{
					Kind:      "dns",
					Server:    addr.IP.String(),
					Port:      addr.Port,
					Domain:    "probe.home.arpa",
					TimeoutMS: 9000,
				}},
			}},
		},
	}

	ctrl := StartController(
		context.Background(),
		[]GroupSpec{spec},
		mockDialer{allowLoopback: true},
		func(routeID, autoTag, targetRouteID, targetTag, detail string, isStartup bool) error { return nil },
	)
	time.Sleep(60 * time.Millisecond) // let startup probe enter UDP Read
	start := time.Now()
	ctrl.Stop()
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("Stop() took %v waiting on blocked UDP DNS read; expected immediate cancel", elapsed)
	}
}

func TestControllerNetworkChangeRetryDriftAndApplyError(t *testing.T) {
	var attempts atomic.Int32
	var inHome atomic.Bool
	inHome.Store(true)

	dnsHost, dnsPort := startMockDNS(t, func(w dns.ResponseWriter, r *dns.Msg) {
		m := new(dns.Msg)
		m.SetReply(r)
		// On attempt 2 (first network-change probe), simulate transient Wi-Fi bring-up miss,
		// then succeed on attempt 3 (retry) so controller must NOT falsely switch to fallback!
		n := attempts.Add(1)
		if inHome.Load() && n != 2 {
			m.Answer = append(m.Answer, &dns.A{
				Hdr: dns.RR_Header{Name: r.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60},
				A:   net.ParseIP("192.168.1.100"),
			})
		} else {
			m.Rcode = dns.RcodeNameError
		}
		_ = w.WriteMsg(m)
	})

	var mu sync.Mutex
	currentTag := "steer-route-wg_home"
	var failNextApply bool
	applyCh := make(chan string, 16)
	applyFn := func(routeID, autoTag, targetRouteID, targetTag, detail string, isStartup bool) error {
		mu.Lock()
		defer mu.Unlock()
		if failNextApply {
			failNextApply = false
			return errors.New("simulated apply failure")
		}
		currentTag = targetTag
		applyCh <- targetRouteID
		return nil
	}
	currentFn := func(autoTag string) string {
		mu.Lock()
		defer mu.Unlock()
		return currentTag
	}

	spec := GroupSpec{
		Members: []string{"direct", "wg_home"},
		Config: model.SelectorAuto{
			Route:           "home",
			Mode:            "rules",
			Fallback:        "wg_home",
			IntervalSeconds: 60,
			FailThreshold:   2,
			Rules: []model.SelectorAutoRule{{
				Name:   "Home",
				Target: "direct",
				Probes: []model.SelectorAutoProbe{{Kind: "dns", Server: dnsHost, Port: dnsPort, Domain: "router.home"}},
			}},
		},
	}

	ctrl := StartControllerWithOptions(
		context.Background(),
		[]GroupSpec{spec},
		mockDialer{allowLoopback: true},
		applyFn,
		ControllerOptions{
			Current:            currentFn,
			NetworkSettleDelay: 15 * time.Millisecond,
			NetworkRetryDelay:  15 * time.Millisecond,
		},
	)
	defer ctrl.Stop()

	// Startup selects direct immediately.
	select {
	case got := <-applyCh:
		if got != "direct" {
			t.Fatalf("expected startup direct, got %s", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for startup switch")
	}

	// Network change with 1 transient miss recovers on retry without switching to wg_home.
	ctrl.Trigger("network-change", true)
	time.Sleep(120 * time.Millisecond)
	select {
	case got := <-applyCh:
		t.Fatalf("transient network-change miss should have recovered on retry, got switch to %s", got)
	default:
	}

	// Simulate external Clash API mutating inner selector to wg_home; next evaluation repairs drift.
	mu.Lock()
	currentTag = "steer-route-wg_home"
	mu.Unlock()
	ctrl.Trigger("manual", true)
	select {
	case got := <-applyCh:
		if got != "direct" {
			t.Fatalf("expected drift repair back to direct, got %s", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for drift repair")
	}

	// Simulate apply failure when leaving home: Status.Target must keep actual active target ("direct").
	inHome.Store(false)
	mu.Lock()
	failNextApply = true
	mu.Unlock()
	ctrl.Trigger("manual", true)
	time.Sleep(100 * time.Millisecond)
	snap := ctrl.Snapshot()["home"]
	if snap.Target != "direct" || snap.Error == "" {
		t.Fatalf("expected apply error to keep actual target direct, got %+v", snap)
	}
}
