// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"net"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/protocol/group"
)

type groupTestDNS struct {
	hits  atomic.Int32
	code  atomic.Int32
	delay time.Duration
	last  byte
}

func (s *groupTestDNS) ServeDNS(w dns.ResponseWriter, q *dns.Msg) {
	s.hits.Add(1)
	time.Sleep(s.delay)
	m := new(dns.Msg).SetRcode(q, int(s.code.Load()))
	if m.Rcode == dns.RcodeSuccess {
		m.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 100}, A: net.IPv4(192, 0, 2, s.last)}}
	}
	_ = w.WriteMsg(m)
}

func (s *groupTestDNS) profile(t *testing.T, id string) model.DNSProfile {
	conn, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &dns.Server{PacketConn: conn, Handler: s}
	go srv.ActivateAndServe()
	t.Cleanup(func() { _ = srv.Shutdown() })
	return model.DNSProfile{ID: id, Enabled: true, Protocol: "udp", Server: "127.0.0.1", ServerPort: conn.LocalAddr().(*net.UDPAddr).Port}
}

func groupDocument(t *testing.T, g model.DNSGroup, servers ...*groupTestDNS) []byte {
	v := model.Intent{Main: model.Main{Enabled: true, LogLevel: "error", DNSGroups: []model.DNSGroup{g}},
		Bootstrap: model.Bootstrap{Protocol: "udp", Server: "127.0.0.1", ServerPort: 1, Strategy: "prefer_ipv4"},
		Routes:    []model.Route{{ID: "d", Kind: "direct", Enabled: true}},
		Rules:     []model.Rule{{ID: "x", DomainMatch: []string{"full:api.campus.test"}, Enabled: true, Route: "d", DNSProfile: "p0"}, {ID: "f", Default: true, Enabled: true, Route: "d", DNSProfile: "p2"}}}
	for i, s := range servers {
		v.DNSProfiles = append(v.DNSProfiles, s.profile(t, "p"+strconv.Itoa(i)))
	}
	doc := compiler.Compile(v, compiler.Options{ClashAPIListen: "off"}).SingBox
	// No TUN, external addresses, or system DNS in these tests.
	obj := map[string]any{"dns": doc["dns"], "outbounds": doc["outbounds"], "log": map[string]any{"disabled": true}}
	raw, err := json.Marshal(obj)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func TestDNSGroupBehavior(t *testing.T) {
	for _, mode := range []string{"fallback", "race", "manual", "default"} {
		t.Run(mode, func(t *testing.T) {
			a, b, other := &groupTestDNS{delay: 38 * time.Millisecond, last: 1}, &groupTestDNS{last: 2}, &groupTestDNS{last: 3}
			g := model.DNSGroup{Profile: "p0", Route: "d", Members: []string{"p0", "p1"}, Strategy: mode, Cache: "off", TimeoutMS: 900, Family: "ipv4", TTL: 43}
			name := "api.campus.test"
			if mode == "default" {
				g.Strategy = "race"
				g.Profile = "p2"
				name = "other.test"
			}
			doc := groupDocument(t, g, a, b, other)
			engine, err := startSingBoxEngine(doc, t.TempDir(), &checkPlatformStub{}, nil)
			if err != nil {
				t.Fatalf("start: %v\n%s", err, doc)
			}
			defer engine.Close()
			run := func(name string, kind uint16) domainAnswer {
				ctx, cancel := context.WithTimeout(engine.runContext, 2*time.Second)
				defer cancel()
				return lookupType(ctx, engine.dnsRouter, name, kind)
			}
			got := run(name, dns.TypeA)
			if len(got.Attempts) == 0 || got.TTL == nil || *got.TTL != 43 {
				t.Fatalf("missing live query evidence %#v", got)
			}
			{
				req := diagnosticRequest()
				req.Target = name
				report := decodeDomain(t, (domainSource{}).report(req, doc, []domainAnswer{got}))
				if report.DNS[0].Resolver == "" || report.DNS[0].Uncertain != "" ||
					g.Strategy == "race" && !strings.Contains(report.DNS[0].Resolver, "并行") ||
					g.Strategy == "fallback" && !strings.Contains(report.DNS[0].Resolver, "主备") {
					t.Fatalf("group preview %+v", report.DNS)
				}
			}
			want := "192.0.2.1"
			if g.Strategy == "race" {
				want = "192.0.2.2"
			}
			if len(got.Addresses) != 1 || got.Addresses[0] != want || other.hits.Load() != 0 {
				t.Fatalf("%+v a=%d b=%d fallback=%d\n%s", got, a.hits.Load(), b.hits.Load(), other.hits.Load(), doc)
			}
			if g.Strategy != "race" && b.hits.Load() != 0 {
				t.Fatal("backup queried on primary success")
			}
			if got = run(name, dns.TypeAAAA); got.State != "无地址" {
				t.Fatal(got)
			}
			if mode == "default" {
				return
			}
			if mode == "fallback" {
				a.code.Store(dns.RcodeNameError)
				if got = run(name, dns.TypeA); got.State != "NXDOMAIN" || b.hits.Load() != 0 {
					t.Fatal("valid NXDOMAIN reached backup", got)
				}
			}
			a.code.Store(dns.RcodeServerFailure)
			if mode == "fallback" {
				if got = run(name, dns.TypeA); len(got.Addresses) != 1 || got.Addresses[0] != "192.0.2.2" {
					t.Fatal(got)
				}
			}
			b.code.Store(dns.RcodeServerFailure)
			if got = run(name, dns.TypeA); got.State != "SERVFAIL" || other.hits.Load() != 0 {
				t.Fatalf("group escaped: %+v other=%d", got, other.hits.Load())
			}
			if got = run("unrelated.test", dns.TypeA); len(got.Addresses) != 1 || got.Addresses[0] != "192.0.2.3" {
				t.Fatalf("unrelated rule captured: %+v", got)
			}
		})
	}
}

func TestDNSGroupSelectorCacheAndObservation(t *testing.T) {
	s := &groupTestDNS{last: 6}
	g := model.DNSGroup{Profile: "p0", Route: "d", Members: []string{"p0"}, Strategy: "manual"}
	raw := groupDocument(t, g, s, &groupTestDNS{}, &groupTestDNS{})
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatal(err)
	}
	obj["outbounds"] = []any{map[string]any{"tag": "a", "type": "direct"}, map[string]any{"tag": "b", "type": "direct"}, map[string]any{"tag": "switch", "type": "selector", "outbounds": []string{"a", "b"}}}
	for _, raw := range obj["dns"].(map[string]any)["servers"].([]any) {
		srv := raw.(map[string]any)
		if strings.Contains(srv["tag"].(string), "-pool-") {
			srv["detour"] = "switch"
		}
	}
	raw, _ = json.Marshal(obj)
	engine, err := startSingBoxEngine(raw, t.TempDir(), &checkPlatformStub{}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	do := func() domainAnswer {
		return lookupType(engine.runContext, engine.dnsRouter, "api.campus.test", dns.TypeA)
	}
	if got := do(); len(got.Attempts) != 1 || got.State != "OK" {
		t.Fatal(got)
	}
	if got := do(); len(got.Attempts) != 0 || got.State != "OK" || s.hits.Load() != 1 {
		t.Fatal("expected cache hit", got)
	}
	ob, _ := engine.box.Outbound().Outbound("switch")
	if !ob.(*group.Selector).SelectOutbound("b") {
		t.Fatal("failed selection")
	}
	if got := do(); len(got.Attempts) != 1 || s.hits.Load() != 2 || got.State != "OK" {
		t.Fatalf("stale cache reused after selector changed: %+v", got)
	}
}
