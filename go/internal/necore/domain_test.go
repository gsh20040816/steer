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
