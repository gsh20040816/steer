// SPDX-License-Identifier: GPL-3.0-or-later
package necore

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/miekg/dns"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
)

func diagnosticRequest() OperationRequest {
	return OperationRequest{Operation: "domain-preview", Target: "api.campus.test", Kind: "tcp", Port: 443, Document: DefaultConfigSeedJSON}
}
func decodeDomain(t *testing.T, response OperationResponse) domainReport {
	t.Helper()
	var report domainReport
	if !response.OK || json.Unmarshal(response.Payload, &report) != nil || len(report.DNS) != 2 || len(report.Routes) == 0 {
		t.Fatalf("no report %s", response.Error)
	}
	return report
}

func TestDomainInputAndOfflineIsolation(t *testing.T) {
	for _, name := range []string{"", "user@campus.test", "https://example.org/?secret", "192.0.2.1", "::1", "localhost", "a..test", "campus.test:443", "*.example.org", "-bad.test", strings.Repeat("a", 64) + ".test"} {
		if diagnosticHost(name) != "" {
			t.Fatalf("invalid host accepted: %q", name)
		}
	}
	if !strings.HasPrefix(diagnosticHost(" 教务.Example. "), "xn--") {
		t.Fatal("IDN")
	}
	req := diagnosticRequest()
	req.Target = "API.Campus.test."
	dir := t.TempDir()
	req.Paths = EnvironmentPaths{ConfigPath: filepath.Join(dir, "config.json"), StateDirectory: filepath.Join(dir, "state"), RunDirectory: filepath.Join(dir, "run")}
	report := decodeDomain(t, HandleOperation(context.Background(), req))
	if report.Host != "api.campus.test" || report.Loaded || len(report.Answers) != 0 || report.Routes[0].IP != "" {
		t.Fatal(report)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 0 {
		t.Fatal("offline inspection wrote to disk")
	}
	req.Operation = "domain-live"
	req.Document = ""
	if NewTunnelManager().HandleControl(req).OK {
		t.Fatal("offline fallback")
	}
	req.Port = 0
	req.Operation = "domain-preview"
	req.Document = DefaultConfigSeedJSON
	if HandleOperation(context.Background(), req).OK {
		t.Fatal("zero port")
	}
}

const diagnosticFixture = `{
"dns":{"servers":[{"type":"udp","tag":"campus-dns","server":"192.0.2.53","server_port":53,"detour":"campus"},{"type":"local","tag":"local"}],
 "rules":[{"type":"logical","mode":"and","rules":[{"domain_suffix":["campus.test"]},{"query_type":["A"]}],"action":"route","server":"campus-dns"},{"domain":["api.campus.test"],"query_type":["AAAA"],"action":"predefined","rcode":"NOERROR"}],"final":"local"},
"route":{"rules":[{"action":"sniff"},{"action":"resolve"},{"ip_cidr":["192.0.2.4/32"],"action":"reject"},{"domain":["api.campus.test"],"network":["tcp"],"port":[443],"action":"route","outbound":"campus"}],"final":"direct"},
"outbounds":[{"type":"selector","tag":"campus","outbounds":["direct","wg-route"],"default":"direct"},{"type":"direct","tag":"direct"},{"type":"selector","tag":"wg-route","outbounds":["wg"]}],
"endpoints":[{"type":"wireguard","tag":"wg","private_key":"MUST_NOT_LEAK"}]}`

func TestDomainNativeOrderAndSelector(t *testing.T) {
	req := diagnosticRequest()
	src := domainSource{preselected: map[string]string{"campus": "wg-route"}}
	response := src.report(req, []byte(diagnosticFixture), []domainAnswer{{Type: "A", Addresses: []string{"192.0.2.4", "192.0.2.5"}}})
	report := decodeDomain(t, response)
	if strings.Contains(string(response.Payload), "MUST_NOT_LEAK") || report.DNS[0].Resolver != "UDP 192.0.2.53:53" || report.DNS[1].Action != "predefined" {
		t.Fatal(report)
	}
	if report.Routes[0].Decision.Action != "reject" || report.Routes[1].Decision.Index != 4 || report.Routes[1].Decision.Uncertain != "" {
		t.Fatal(report)
	}
	for _, d := range []domainDecision{report.DNS[0], report.Routes[1].Decision} {
		if len(d.Steps) != 3 || d.Steps[0].Choice != "pending" || d.Steps[2].Kind != "wireguard" {
			t.Fatal(d)
		}
	}
	req.Kind = "udp"
	other := decodeDomain(t, src.report(req, []byte(diagnosticFixture), nil))
	if other.Routes[0].Decision.Index != 0 || other.Routes[0].Decision.Steps[0].Tag != "direct" {
		t.Fatal(other)
	}
	req.Target = "notcampus.test"
	if decodeDomain(t, src.report(req, []byte(diagnosticFixture), nil)).DNS[0].Server != "local" {
		t.Fatal("suffix boundary")
	}
	req = diagnosticRequest()
	missing := strings.Replace(diagnosticFixture, `{"action":"sniff"}`, `{"rule_set":["remote"],"action":"reject"}`, 1)
	uncertain := decodeDomain(t, src.report(req, []byte(missing), nil))
	if uncertain.Routes[0].Decision.Uncertain == "" {
		t.Fatal("missing precondition treated as known")
	}
}

// A real, isolated engine with literal, predefined answers. No TUN, sockets,
// external resolver or connection to the diagnostic target.
func TestDomainLivePredefined(t *testing.T) {
	const doc = `{"log":{"disabled":true},"dns":{"servers":[{"type":"local","tag":"fallback"}],"rules":[{"domain":["api.campus.test"],"query_type":["A"],"action":"predefined","answer":["api.campus.test. 60 IN A 192.0.2.42"]},{"domain":["api.campus.test"],"query_type":["AAAA"],"action":"predefined","rcode":"NXDOMAIN"}]},"outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"pick","outbounds":["direct"]}],"route":{"rules":[{"domain":["api.campus.test"],"outbound":"pick"}],"final":"direct"}}`
	engine, err := startSingBoxEngine([]byte(doc), t.TempDir(), &checkPlatformStub{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	manager := NewTunnelManager()
	manager.engine = engine
	req := diagnosticRequest()
	req.Operation = "domain-live"
	req.Document = ""
	report := decodeDomain(t, manager.HandleControl(req))
	if !report.Loaded || len(report.Answers) != 2 || report.Answers[1].State != "NXDOMAIN" || report.Routes[0].IP != "192.0.2.42" || report.Routes[0].Decision.Steps[0].Choice != "live" {
		t.Fatal(report)
	}
	req.QuerySystem = true
	if manager.HandleControl(req).OK {
		t.Fatal("system request in tunnel")
	}
}

type blockedDNS struct {
	adapter.DNSRouter
	started chan struct{}
}

func (b blockedDNS) Exchange(ctx context.Context, _ *dns.Msg, _ adapter.DNSQueryOptions) (*dns.Msg, error) {
	b.started <- struct{}{}
	<-ctx.Done()
	return nil, ctx.Err()
}
func TestDomainQueryDoesNotLockTunnel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ch := make(chan struct{}, 2)
	manager := NewTunnelManager()
	manager.engine = &boxEngine{box: &box.Box{}, runContext: ctx, dnsRouter: blockedDNS{started: ch}}
	req := diagnosticRequest()
	req.Document = ""
	req.Operation = "domain-live"
	replies := make(chan OperationResponse, 1)
	go func() { replies <- manager.HandleControl(req) }()
	for range 2 {
		select {
		case <-ch:
		case <-time.After(time.Second):
			t.Fatal("serial queries")
		}
	}
	if !manager.mu.TryLock() {
		t.Fatal("tunnel locked during DNS")
	}
	manager.engine = nil
	manager.mu.Unlock()
	cancel()
	select {
	case a := <-replies:
		if a.OK || !strings.Contains(a.Error, "内核已切换") {
			t.Fatal(a)
		}
	case <-time.After(time.Second):
		t.Fatal("uncancellable DNS")
	}
}

func TestDiagnosticIPTargetPreviewAndLive(t *testing.T) {
	// Valid IPv4, IPv6, bracketed IPv6, IPv4-mapped IPv6.
	cases := map[string]string{
		"192.0.2.4":         "192.0.2.4",
		" 2001:0db8::0001 ": "2001:db8::1",
		"[2001:db8::2]":     "2001:db8::2",
		"::ffff:192.0.2.5":  "192.0.2.5",
	}
	for raw, want := range cases {
		got, isIP := diagnosticTarget(raw)
		if !isIP || got != want {
			t.Fatalf("diagnosticTarget(%q) = (%q, %v), want (%q, true)", raw, got, isIP, want)
		}
	}
	// Reject bracketed IPv4, zone IDs, IP with port, invalid IPs.
	for _, bad := range []string{"[192.0.2.4]", "fe80::1%en0", "192.0.2.4:443", "192.0.2.999", "https://192.0.2.4/"} {
		if got, _ := diagnosticTarget(bad); got != "" {
			t.Fatalf("invalid target accepted: %q -> %q", bad, got)
		}
	}
	// Offline IP diagnosis: skips DNS, evaluates IP CIDR rules directly, ignores domain rules.
	req := diagnosticRequest()
	req.Target = "192.0.2.4"
	req.QuerySystem = true // ignored for IP literals
	src := domainSource{preselected: map[string]string{"campus": "wg-route"}}
	resp := src.report(req, []byte(diagnosticFixture), nil)
	if !resp.OK {
		t.Fatalf("ip preview failed: %s", resp.Error)
	}
	var report domainReport
	if err := json.Unmarshal(resp.Payload, &report); err != nil {
		t.Fatal(err)
	}
	if report.Host != "192.0.2.4" || len(report.DNS) != 0 || len(report.Answers) != 0 || len(report.Routes) != 1 {
		t.Fatalf("unexpected ip report: %+v", report)
	}
	if report.Routes[0].IP != "192.0.2.4" || report.Routes[0].Decision.Action != "reject" || report.Routes[0].Decision.Index != 3 {
		t.Fatalf("expected ip_cidr reject rule #3, got %+v", report.Routes[0])
	}

	// Non-matching IP falls through to final (not domain rule #4).
	req.Target = "192.0.2.99"
	resp2 := src.report(req, []byte(diagnosticFixture), nil)
	var report2 domainReport
	if !resp2.OK || json.Unmarshal(resp2.Payload, &report2) != nil {
		t.Fatalf("ip fallback failed: %+v", resp2)
	}
	if report2.Routes[0].Decision.Index != 0 || report2.Routes[0].Decision.Steps[0].Tag != "direct" {
		t.Fatalf("expected final direct, got %+v", report2.Routes[0])
	}

	// Live IP diagnosis skips DNS lookup completely (even with a blocking DNS router).
	const liveDoc = `{"log":{"disabled":true},"dns":{"servers":[{"type":"local","tag":"fallback"}]},"outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"pick","outbounds":["direct"]}],"route":{"rules":[{"ip_cidr":["2001:db8::/32"],"outbound":"pick"}],"final":"direct"}}`
	engine, err := startSingBoxEngine([]byte(liveDoc), t.TempDir(), &checkPlatformStub{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	engine.dnsRouter = blockedDNS{started: make(chan struct{}, 1)}
	manager := NewTunnelManager()
	manager.engine = engine
	liveReq := OperationRequest{Operation: "domain-live", Target: "[2001:0db8::42]", Kind: "tcp", Port: 443}
	liveResp := manager.HandleControl(liveReq)
	var liveReport domainReport
	if !liveResp.OK || json.Unmarshal(liveResp.Payload, &liveReport) != nil {
		t.Fatalf("live ip diagnose failed: %s", liveResp.Error)
	}
	if !liveReport.Loaded || liveReport.Host != "2001:db8::42" || len(liveReport.DNS) != 0 || len(liveReport.Answers) != 0 {
		t.Fatalf("unexpected live ip report: %+v", liveReport)
	}
	if len(liveReport.Routes) != 1 || liveReport.Routes[0].IP != "2001:db8::42" || liveReport.Routes[0].Decision.Index != 1 || liveReport.Routes[0].Decision.Steps[0].Choice != "live" {
		t.Fatalf("unexpected live ip route: %+v", liveReport.Routes)
	}
}
