// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/protocol/group"
	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
	"github.com/steer-org/steer/go/internal/smartswitch"
)

// redirectDialer forwards probes targeted at a valid non-loopback TEST-NET IP
// (192.0.2.53) to a local mock UDP server through the real sing-box direct outbound.
type redirectDialer struct {
	inner  smartswitch.Dialer
	from   string
	target string
}

func (r redirectDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if address == r.from {
		address = r.target
	}
	return r.inner.DialContext(ctx, network, address)
}

func (r redirectDialer) WANInfo() smartswitch.WANInfo {
	return r.inner.WANInfo()
}

func TestSmartSwitchNestedSelectorAndLiveSingBox(t *testing.T) {
	var atHome atomic.Bool
	atHome.Store(true)

	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	dnsSrv := &dns.Server{
		PacketConn: pc,
		Handler: dns.HandlerFunc(func(w dns.ResponseWriter, r *dns.Msg) {
			m := new(dns.Msg)
			m.SetReply(r)
			if atHome.Load() {
				m.Answer = append(m.Answer, &dns.A{
					Hdr: dns.RR_Header{Name: r.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60},
					A:   net.ParseIP("192.168.1.100"),
				})
			} else {
				m.Rcode = dns.RcodeNameError
			}
			_ = w.WriteMsg(m)
		}),
	}
	go func() { _ = dnsSrv.ActivateAndServe() }()
	defer dnsSrv.Shutdown()
	mockAddr := pc.LocalAddr().String()

	// Separate DNS server for the engine's business DNS lookup so we can test
	// that startup apply does NOT clear cached DNS entries while a real switch DOES.
	bizDNS := &groupTestDNS{last: 9}
	bizProfile := bizDNS.profile(t, "public")

	v := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "error",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{{
				Route:           "home",
				Mode:            "rules",
				DefaultAuto:     true,
				Fallback:        "proxy",
				IntervalSeconds: 60,
				FailThreshold:   2,
				Rules: []model.SelectorAutoRule{{
					Name:   "Home Router DNS",
					Target: "direct",
					Probes: []model.SelectorAutoProbe{{
						Kind:      "dns",
						Server:    "192.0.2.53",
						Port:      53,
						Domain:    "router.home.arpa",
						ExpectIPs: []string{"192.168.1.100"},
					}},
				}},
			}},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes:     []model.Node{{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080}},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single", Node: "n1"},
			{ID: "home", Enabled: true, Name: "家庭内网", Kind: "selector", Members: []string{"direct", "proxy"}},
		},
		DNSProfiles: []model.DNSProfile{bizProfile},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "home"}},
	}

	if check := model.Validate(v); !check.OK {
		t.Fatalf("intent validation failed: %+v", check.Errors)
	}

	// Verify offline preselection supports selecting "smart" on a smart-switched selector.
	var pending nextExits
	var entry nextExit
	entry.ID.Route = "home"
	entry.Target = "steer-route-home-smart"
	entry.Kind = "smart"
	pending = append(pending, entry)
	resolved := pending.resolve(v)
	if resolved["steer-route-home"] != "steer-route-home-smart" {
		t.Fatalf("expected nextExit smart preselection to resolve, got %#v", resolved)
	}

	stateDir := t.TempDir()
	compiled := compiler.Compile(v, compiler.Options{
		StateDirectory: stateDir,
		ClashAPIListen: "off",
	})
	if routeObj, ok := compiled.SingBox["route"].(map[string]any); ok {
		delete(routeObj, "auto_detect_interface")
	}
	// Route the test business DNS directly so cache behavior can be observed locally.
	if dnsObj, ok := compiled.SingBox["dns"].(map[string]any); ok {
		for _, srv := range dnsObj["servers"].([]any) {
			delete(srv.(map[string]any), "detour")
		}
	}
	raw, err := json.Marshal(compiled.SingBox)
	if err != nil {
		t.Fatal(err)
	}

	engine, err := startSingBoxEngine(raw, stateDir, &checkPlatformStub{}, nil)
	if err != nil {
		t.Fatalf("start sing-box with nested selector: %v", err)
	}
	defer engine.Close()

	directOB, ok := engine.box.Outbound().Outbound("steer-route-direct")
	if !ok {
		t.Fatal("missing direct outbound")
	}
	outerOB, ok := engine.box.Outbound().Outbound("steer-route-home")
	if !ok {
		t.Fatal("missing outer selector")
	}
	outerSel := outerOB.(*group.Selector)
	innerOB, ok := engine.box.Outbound().Outbound("steer-route-home-smart")
	if !ok {
		t.Fatal("missing inner smart selector")
	}
	innerSel := innerOB.(*group.Selector)

	if outerSel.Selected("tcp").Tag() != "steer-route-home-smart" {
		t.Fatalf("expected default_auto to select steer-route-home-smart, got %s", outerSel.Selected("tcp").Tag())
	}

	// Warm DNS cache before startup probe; startup apply must NOT clear cached entries.
	if got := lookupType(engine.runContext, engine.dnsRouter, "cached.home.test", dns.TypeA); got.State != "OK" || bizDNS.hits.Load() != 1 {
		t.Fatalf("expected initial DNS lookup to hit upstream once: %+v hits=%d", got, bizDNS.hits.Load())
	}

	dialer := redirectDialer{
		inner:  neSmartSwitchDialer{outbound: directOB},
		from:   "192.0.2.53:53",
		target: mockAddr,
	}
	specs := smartswitch.ExtractSpecs(v)
	logs := newLogBuffer(32, "")
	ctrl := smartswitch.StartControllerWithOptions(
		engine.runContext,
		specs,
		dialer,
		func(routeID, autoTag, targetRouteID, targetTag, detail string, isStartup bool) error {
			return applySmartSwitchToEngine(engine, logs, routeID, autoTag, targetRouteID, targetTag, detail, isStartup)
		},
		smartswitch.ControllerOptions{
			Current:            func(autoTag string) string { return currentSmartSwitchSelection(engine, autoTag) },
			NetworkSettleDelay: 15 * time.Millisecond,
			NetworkRetryDelay:  15 * time.Millisecond,
		},
	)
	defer ctrl.Stop()

	waitForRealTag := func(want string) {
		t.Helper()
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			if group.RealTag(outerSel, "tcp") == want && ctrl.Snapshot()["home"].TargetTag == want {
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for real tag %s, got %s (inner=%s, status=%+v)",
			want, group.RealTag(outerSel, "tcp"), innerSel.Selected("tcp").Tag(), ctrl.Snapshot()["home"])
	}

	// At home: real outbound resolves through outer -> inner -> direct.
	waitForRealTag("steer-route-direct")

	// Startup apply must NOT have wiped the cached DNS record.
	if got := lookupType(engine.runContext, engine.dnsRouter, "cached.home.test", dns.TypeA); got.State != "OK" || bizDNS.hits.Load() != 1 {
		t.Fatalf("startup smart-switch apply wiped DNS cache: hits=%d got=%+v", bizDNS.hits.Load(), got)
	}

	// Leave home & trigger network change: switches to proxy and clears DNS cache.
	atHome.Store(false)
	ctrl.Trigger("network-change", true)
	waitForRealTag("steer-route-proxy")

	if got := lookupType(engine.runContext, engine.dnsRouter, "cached.home.test", dns.TypeA); got.State != "OK" || bizDNS.hits.Load() != 2 {
		t.Fatalf("expected real post-startup switch to clear DNS cache: hits=%d got=%+v", bizDNS.hits.Load(), got)
	}

	// User manually locks outer selector to direct: auto controller must not override user choice.
	if !outerSel.SelectOutbound("steer-route-direct") {
		t.Fatal("manual select failed")
	}
	atHome.Store(true)
	ctrl.Trigger("network-change", true)
	time.Sleep(150 * time.Millisecond)
	if outerSel.Selected("tcp").Tag() != "steer-route-direct" {
		t.Fatalf("user manual override was overwritten: %s", outerSel.Selected("tcp").Tag())
	}
	if !outerSel.SelectOutbound("steer-route-home-smart") {
		t.Fatal("switch back to smart failed")
	}
	waitForRealTag("steer-route-direct")

	// Verify TunnelManager rejects direct select-proxy on internal -smart selector.
	mgr := &TunnelManager{activeValue: v}
	if !mgr.isInternalSmartSwitchGroupLocked("steer-route-home-smart") {
		t.Fatal("expected steer-route-home-smart to be recognized as internal smart-switch group")
	}
	if mgr.isInternalSmartSwitchGroupLocked("steer-route-home") {
		t.Fatal("outer selector steer-route-home must remain user-selectable")
	}

	// Dry-run probe endpoint rejects invalid loopback config with validation error.
	badCfg := v.Main.SelectorAutos[0]
	badCfg.Rules = []model.SelectorAutoRule{{
		Target: "direct",
		Probes: []model.SelectorAutoProbe{{Kind: "dns", Server: "127.0.0.1", Domain: "router.home.arpa"}},
	}}
	badReq, _ := json.Marshal(smartSwitchProbeRequest{Config: badCfg, Members: []string{"direct", "proxy"}})
	badResp := handleOfflineSmartSwitchProbe(context.Background(), string(badReq))
	if badResp.OK || !strings.Contains(badResp.Error, "探针配置无效") {
		t.Fatalf("expected invalid probe config to be rejected by dry-run endpoint, got %+v", badResp)
	}
}

func startMockHomeDNSServer(t *testing.T, hit *atomic.Bool) (string, func()) {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	dnsSrv := &dns.Server{
		PacketConn: pc,
		Handler: dns.HandlerFunc(func(w dns.ResponseWriter, r *dns.Msg) {
			m := new(dns.Msg)
			m.SetReply(r)
			if hit.Load() {
				m.Answer = append(m.Answer, &dns.A{
					Hdr: dns.RR_Header{Name: r.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60},
					A:   net.ParseIP("192.168.1.100"),
				})
			} else {
				m.Rcode = dns.RcodeNameError
			}
			_ = w.WriteMsg(m)
		}),
	}
	go func() { _ = dnsSrv.ActivateAndServe() }()
	return pc.LocalAddr().String(), func() { _ = dnsSrv.Shutdown() }
}

func TestSmartSwitchMultiNodePoolAndLiveSingBox(t *testing.T) {
	var useNode1 atomic.Bool
	useNode1.Store(true)
	mockAddr, closeDNS := startMockHomeDNSServer(t, &useNode1)
	defer closeDNS()

	v := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "error",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{{
				Route:           "proxy",
				Mode:            "script",
				DefaultAuto:     true,
				Fallback:        model.SelectorAutoURLTestTarget,
				IntervalSeconds: 60,
				FailThreshold:   1,
				Script: `def select(ctx):
    res = ctx.dns("192.0.2.53:53", "router.home.arpa")
    if res.ok and "192.168.1.100" in res.ips:
        return "n1"
    return "@auto"
`,
			}},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes: []model.Node{
			{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080},
			{ID: "n2", Enabled: true, Type: "socks", Server: "198.51.100.2", ServerPort: 1080},
		},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Name: "Proxy", Kind: "single", Nodes: []string{"n1", "n2"}},
		},
		DNSProfiles: []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "proxy"}},
	}

	if check := model.Validate(v); !check.OK {
		t.Fatalf("multi-node pool smart switch validation failed: %+v", check.Errors)
	}

	// Verify nextExits accepts both "auto" (urltest) and "smart" (smart-switch) on multi-node single routes.
	var pending nextExits
	var entry nextExit
	entry.ID.Route = "proxy"
	entry.Target = "steer-route-proxy-smart"
	entry.Kind = "smart"
	pending = append(pending, entry)
	if resolved := pending.resolve(v); resolved["steer-route-proxy"] != "steer-route-proxy-smart" {
		t.Fatalf("expected multi-node smart preselection to resolve, got %#v", resolved)
	}

	stateDir := t.TempDir()
	compiled := compiler.Compile(v, compiler.Options{StateDirectory: stateDir, ClashAPIListen: "off"})
	if routeObj, ok := compiled.SingBox["route"].(map[string]any); ok {
		delete(routeObj, "auto_detect_interface")
	}
	// Assert compiler emitted the real urltest (-auto) alongside the smart selector (-smart),
	// then replace urltest with selector in this offline -race test (matching portcheck_darwin_test.go)
	// so sing-box's background URLTestGroup.PostStart does not dial external URLs or race with ReferenceManager.
	sawURLTest := false
	for _, entry := range compiled.SingBox["outbounds"].([]any) {
		o := entry.(map[string]any)
		if o["tag"] == "steer-route-proxy-auto" && o["type"] == "urltest" {
			sawURLTest = true
			o["type"] = "selector"
			for k := range o {
				if k != "tag" && k != "outbounds" && k != "type" {
					delete(o, k)
				}
			}
		}
	}
	if !sawURLTest {
		t.Fatal("expected compiler to emit steer-route-proxy-auto urltest outbound")
	}
	raw, err := json.Marshal(compiled.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	engine, err := startSingBoxEngine(raw, stateDir, &checkPlatformStub{}, nil)
	if err != nil {
		t.Fatalf("start sing-box with multi-node smart selector + urltest: %v", err)
	}
	defer engine.Close()

	directOB, _ := engine.box.Outbound().Outbound("steer-route-direct")
	outerOB, ok := engine.box.Outbound().Outbound("steer-route-proxy")
	if !ok {
		t.Fatal("missing steer-route-proxy")
	}
	outerSel := outerOB.(*group.Selector)
	smartOB, ok := engine.box.Outbound().Outbound("steer-route-proxy-smart")
	if !ok {
		t.Fatal("missing steer-route-proxy-smart")
	}
	smartSel := smartOB.(*group.Selector)
	if _, ok := engine.box.Outbound().Outbound("steer-route-proxy-auto"); !ok {
		t.Fatal("missing steer-route-proxy-auto urltest outbound")
	}
	if outerSel.Selected("tcp").Tag() != "steer-route-proxy-smart" {
		t.Fatalf("expected outer default steer-route-proxy-smart, got %s", outerSel.Selected("tcp").Tag())
	}

	dialer := redirectDialer{
		inner:  neSmartSwitchDialer{outbound: directOB},
		from:   "192.0.2.53:53",
		target: mockAddr,
	}
	ctrl := smartswitch.StartControllerWithOptions(
		engine.runContext,
		smartswitch.ExtractSpecs(v),
		dialer,
		func(groupTag, autoTag, targetID, targetTag, detail string, isStartup bool) error {
			return applySmartSwitchToEngine(engine, nil, groupTag, autoTag, targetID, targetTag, detail, isStartup)
		},
		smartswitch.ControllerOptions{
			Current:            func(autoTag string) string { return currentSmartSwitchSelection(engine, autoTag) },
			NetworkSettleDelay: 15 * time.Millisecond,
			NetworkRetryDelay:  15 * time.Millisecond,
		},
	)
	defer ctrl.Stop()

	waitForSmartTarget := func(wantTag string) {
		t.Helper()
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			if smartSel.Selected("tcp").Tag() == wantTag && ctrl.Snapshot()["proxy"].TargetTag == wantTag {
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for smart target %s, got %s (status=%+v)",
			wantTag, smartSel.Selected("tcp").Tag(), ctrl.Snapshot()["proxy"])
	}

	// Hit -> routes directly to node n1.
	waitForSmartTarget("steer-route-proxy-node-n1")

	// Miss -> delegates to @auto (urltest outbound steer-route-proxy-auto).
	useNode1.Store(false)
	ctrl.Trigger("network-change", true)
	waitForSmartTarget("steer-route-proxy-auto")
}

func TestSmartSwitchMultiPolicyActiveOnlyProbing(t *testing.T) {
	var campusOK atomic.Bool
	campusOK.Store(true)
	mockAddr, closeDNS := startMockHomeDNSServer(t, &campusOK)
	defer closeDNS()

	v := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "error",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{
				{
					ID: "campus", Name: "校园 DNS", Route: "campus", Mode: "rules", DefaultAuto: true, Fallback: "proxy", IntervalSeconds: 60, FailThreshold: 1,
					Rules: []model.SelectorAutoRule{{
						Name: "校园 DNS 可达", Target: "direct",
						Probes: []model.SelectorAutoProbe{{Kind: "dns", Server: "192.0.2.53", Port: 53, Domain: "intranet.campus.example"}},
					}},
				},
				{
					ID: "alt", Name: "备用策略", Route: "campus", Mode: "rules", DefaultAuto: false, Fallback: "direct", IntervalSeconds: 60, FailThreshold: 1,
					Rules: []model.SelectorAutoRule{{
						Name: "备用探测", Target: "proxy",
						Probes: []model.SelectorAutoProbe{{Kind: "dns", Server: "192.0.2.53", Port: 53, Domain: "intranet.campus.example"}},
					}},
				},
			},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes:     []model.Node{{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080}},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single", Node: "n1"},
			{ID: "campus", Enabled: true, Name: "校园网", Kind: "selector", Members: []string{"direct", "proxy"}},
		},
		DNSProfiles: []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "campus"}},
	}

	if check := model.Validate(v); !check.OK {
		t.Fatalf("multi-policy intent validation failed: %+v", check.Errors)
	}

	stateDir := t.TempDir()
	compiled := compiler.Compile(v, compiler.Options{StateDirectory: stateDir, ClashAPIListen: "off"})
	if routeObj, ok := compiled.SingBox["route"].(map[string]any); ok {
		delete(routeObj, "auto_detect_interface")
	}
	raw, err := json.Marshal(compiled.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	engine, err := startSingBoxEngine(raw, stateDir, &checkPlatformStub{}, nil)
	if err != nil {
		t.Fatalf("start sing-box multi-policy: %v", err)
	}
	defer engine.Close()

	directOB, _ := engine.box.Outbound().Outbound("steer-route-direct")
	outerOB, _ := engine.box.Outbound().Outbound("steer-route-campus")
	outerSel := outerOB.(*group.Selector)
	if outerSel.Selected("tcp").Tag() != "steer-route-campus-smart-campus" {
		t.Fatalf("expected default active policy steer-route-campus-smart-campus, got %s", outerSel.Selected("tcp").Tag())
	}

	dialer := redirectDialer{inner: neSmartSwitchDialer{outbound: directOB}, from: "192.0.2.53:53", target: mockAddr}
	currentFn := func(tag string) string { return currentSmartSwitchSelection(engine, tag) }
	ctrl := smartswitch.StartControllerWithOptions(
		engine.runContext,
		smartswitch.ExtractSpecs(v),
		dialer,
		func(groupTag, autoTag, targetID, targetTag, detail string, isStartup bool) error {
			return applySmartSwitchToEngine(engine, nil, groupTag, autoTag, targetID, targetTag, detail, isStartup)
		},
		smartswitch.ControllerOptions{
			Current:            currentFn,
			OuterSelected:      currentFn,
			NetworkSettleDelay: 10 * time.Millisecond,
			NetworkRetryDelay:  10 * time.Millisecond,
		},
	)
	defer ctrl.Stop()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		snap := ctrl.Snapshot()
		if snap["campus#campus"].LastCheckedUnix > 0 && snap["campus#campus"].Target == "direct" {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	snap := ctrl.Snapshot()
	if !snap["campus#campus"].Active || snap["campus#campus"].Target != "direct" {
		t.Fatalf("expected active campus policy to probe and pick direct, got %+v", snap["campus#campus"])
	}
	if snap["campus#alt"].Active || snap["campus#alt"].LastCheckedUnix != 0 {
		t.Fatalf("expected inactive alt policy to stay idle with zero probes, got %+v", snap["campus#alt"])
	}

	// Switch outer selector to alt policy -> NotifyGroupSelection wakes alt immediately and pauses campus.
	if !outerSel.SelectOutbound("steer-route-campus-smart-alt") {
		t.Fatal("failed to select alt smart policy")
	}
	ctrl.NotifyGroupSelection("steer-route-campus", "steer-route-campus-smart-alt")

	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		s := ctrl.Snapshot()
		if s["campus#alt"].Active && s["campus#alt"].LastCheckedUnix > 0 && s["campus#alt"].Target == "proxy" && !s["campus#campus"].Active {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for alt policy activation, got %+v", ctrl.Snapshot())
}
