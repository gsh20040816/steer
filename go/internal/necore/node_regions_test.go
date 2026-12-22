// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/miekg/dns"
)

func TestNodeRegionAddressSelection(t *testing.T) {
	fake := netip.MustParseAddr("198.19.1.2")
	private := netip.MustParseAddr("fd00::7")
	v4 := netip.MustParseAddr("8.8.8.8")
	v6 := netip.MustParseAddr("2606:4700:4700::1111")
	for _, tc := range []struct {
		input    []netip.Addr
		strategy string
		want     []string
		retry    bool
	}{
		{nil, "", nil, false},
		{[]netip.Addr{private}, "", nil, false},
		{[]netip.Addr{fake, private}, "", nil, true},
		{[]netip.Addr{fake, v6, v4, v4}, "prefer_ipv4", []string{v4.String(), v6.String()}, false},
		{[]netip.Addr{private, v4, v6}, "prefer_ipv6", []string{v6.String(), v4.String()}, false},
	} {
		got, retry := nodeAddresses(tc.input, tc.strategy)
		if !slices.Equal(got.Addresses, tc.want) || retry != tc.retry {
			t.Fatalf("input %v: addresses=%v retry=%v", tc.input, got.Addresses, retry)
		}
	}
}

func TestNodeRegionRetryStaysOnConfiguredServer(t *testing.T) {
	profile := model.DNSProfile{QueryRoute: "local", Enabled: true, Protocol: "https", Server: "1.1.1.1", TLSServerName: "1.1.1.1", ServerPort: 443}
	config := nodeDNS{Routes: []model.Route{{ID: "local", Enabled: true, Kind: "direct"}}, Bootstrap: model.Bootstrap{Server: profile.Server}, Profiles: []model.DNSProfile{profile}}
	if !config.canRetryHTTPS() {
		t.Fatal("expected same-server HTTPS")
	}
	for _, mutate := range []func(*model.DNSProfile){
		func(p *model.DNSProfile) { p.Server = "8.8.8.8"; p.TLSServerName = p.Server },
		func(p *model.DNSProfile) { p.Protocol = "udp" },
		func(p *model.DNSProfile) { p.Enabled = false },
		func(p *model.DNSProfile) { p.Insecure = true },
		func(p *model.DNSProfile) { p.QueryRoute = "proxy" },
		func(p *model.DNSProfile) { p.QueryRoute = "" },
		func(p *model.DNSProfile) { p.Path = "/custom" },
		func(p *model.DNSProfile) { p.ServerPort = 8443 },
		func(p *model.DNSProfile) { p.TLSServerName = "other.test" },
	} {
		config.Profiles[0] = profile
		mutate(&config.Profiles[0])
		if config.canRetryHTTPS() {
			t.Fatalf("unsafe retry: %+v", config.Profiles[0])
		}
	}
}

func TestNodeRegionNoInitializationOrPrivateLookup(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.json")
	for _, host := range []string{"localhost", "node.local", "host.home.arpa", "site.onion", "1.2.3.4", "user@host.test", "server.example.com"} {
		res := HandleOperation(context.Background(), OperationRequest{Operation: "node-resolve", Target: host, Paths: EnvironmentPaths{ConfigPath: path}})
		if res.OK || (host != "server.example.com" && res.Error != "节点域名不可用于地区查询") {
			t.Fatal(host, res.Error)
		}
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("created saved config")
	}
}

func TestNodeRegionHTTPSResponse(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var q dns.Msg
		body, err := io.ReadAll(r.Body)
		if err != nil || q.Unpack(body) != nil || len(q.Question) != 1 || r.Method != "POST" || r.Header.Get("Content-Type") != "application/dns-message" {
			t.Error("bad DNS request")
			return
		}
		reply := new(dns.Msg).SetReply(&q)
		if r.URL.Path == "/bad" {
			reply.Question[0].Name = "other.test."
		}
		for _, record := range []string{"host.test. 60 IN CNAME target.test.", "unrelated.test. 60 IN A 9.9.9.9", "target.test. 60 IN A 8.8.8.8"} {
			rr, _ := dns.NewRR(record)
			reply.Answer = append(reply.Answer, rr)
		}
		wire, _ := reply.Pack()
		w.Header().Set("Content-Type", "application/dns-message")
		_, _ = w.Write(wire)
	}))
	defer server.Close()
	if ips := nodeHTTPSQuery(t.Context(), server.URL, "host.test", dns.TypeA); len(ips) != 1 || ips[0].String() != "8.8.8.8" {
		t.Fatalf("incorrect CNAME resolution: %v", ips)
	}
	if ips := nodeHTTPSQuery(t.Context(), server.URL+"/bad", "host.test", dns.TypeA); len(ips) != 0 {
		t.Fatal("accepted unrelated answer")
	}
}

func TestNodeRegionUsesSavedBootstrap(t *testing.T) {
	conn, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &dns.Server{PacketConn: conn, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, q *dns.Msg) {
		a := new(dns.Msg).SetReply(q)
		if q.Question[0].Qtype == dns.TypeA && q.Question[0].Name == "edge.example.test." {
			rr, _ := dns.NewRR("edge.example.test. 60 IN A 8.8.8.8")
			a.Answer = []dns.RR{rr}
		}
		_ = w.WriteMsg(a)
	})}
	go srv.ActivateAndServe()
	defer srv.Shutdown()
	path := filepath.Join(t.TempDir(), "config.json")
	data, _ := json.Marshal(nodeDNS{Bootstrap: model.Bootstrap{Server: "127.0.0.1", ServerPort: conn.LocalAddr().(*net.UDPAddr).Port, Protocol: "udp", Strategy: "ipv4_only"}})
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	var a domainAnswer
	res := HandleOperation(t.Context(), OperationRequest{Operation: "node-resolve", Target: "Edge.Example.Test.", Paths: EnvironmentPaths{ConfigPath: path}})
	if !res.OK || json.Unmarshal(res.Payload, &a) != nil || !slices.Equal(a.Addresses, []string{"8.8.8.8"}) {
		t.Fatalf("bootstrap failure %s %v", res.Error, a.Addresses)
	}
}
