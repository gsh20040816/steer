// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestCompileDefaultInterfaceAndDomainStrategy(t *testing.T) {
	intent := representativeIntent()
	intent.Main.DefaultInterface = "eth1"
	intent.Bootstrap.Strategy = ""
	intent.DNSProfiles[0].Server = "dns.alidns.com"
	intent.DNSProfiles[0].DomainStrategy = "prefer_ipv6"

	out := Compile(intent, testOptions())
	route := out.SingBox["route"].(map[string]any)
	if route["default_interface"] != "eth1" {
		t.Fatalf("expected default_interface=eth1, got %#v", route["default_interface"])
	}
	if _, exists := route["auto_detect_interface"]; exists {
		t.Fatalf("auto_detect_interface must be omitted when default_interface is set")
	}
	defaultResolver := route["default_domain_resolver"].(map[string]any)
	if _, exists := defaultResolver["strategy"]; exists {
		t.Fatalf("empty bootstrap strategy should be omitted, got %#v", defaultResolver)
	}

	servers := out.SingBox["dns"].(map[string]any)["servers"].([]any)
	foundDNSOverride := false
	for _, raw := range servers {
		srv := raw.(map[string]any)
		if srv["server"] == "dns.alidns.com" {
			resolver := srv["domain_resolver"].(map[string]any)
			if resolver["strategy"] == "prefer_ipv6" {
				foundDNSOverride = true
			}
		}
	}
	if !foundDNSOverride {
		t.Fatalf("expected DNS profile domain_strategy override to prefer_ipv6: %#v", servers)
	}
}

func TestCompileAutoUnderlayAndBootstrapDNS(t *testing.T) {
	intent := representativeIntent()
	intent.Main.InfraDomains = []string{"ntp.aliyun.com"}
	// Add an unreferenced enabled node that should NOT leak into underlay.
	unused := intent.Nodes[0]
	unused.ID = "unused_node"
	unused.Server = "unused.example.net"
	intent.Nodes = append(intent.Nodes, unused)

	out := Compile(intent, testOptions())
	if !reflect.DeepEqual(out.Underlay.IPv4, []string{intent.Bootstrap.Server}) {
		t.Fatalf("unexpected underlay IPv4: %#v", out.Underlay.IPv4)
	}
	wantDomains := []string{intent.Nodes[0].Server, "ntp.aliyun.com"}
	if !reflect.DeepEqual(out.Underlay.Domains, wantDomains) {
		t.Fatalf("expected underlay domains %v, got %v", wantDomains, out.Underlay.Domains)
	}

	dnsRules := out.SingBox["dns"].(map[string]any)["rules"].([]any)
	first := dnsRules[0].(map[string]any)
	if first["server"] != BootstrapDNSServerTag || !reflect.DeepEqual(first["domain"], wantDomains) {
		t.Fatalf("expected underlay domains routed to bootstrap first, got %#v", first)
	}

	routeRules := out.SingBox["route"].(map[string]any)["rules"].([]any)
	foundUnderlayIP, foundUnderlayDomain := false, false
	for _, raw := range routeRules {
		rule := raw.(map[string]any)
		if rule["outbound"] == "steer-route-direct" && reflect.DeepEqual(rule["ip_cidr"], []string{"1.1.1.1/32"}) {
			foundUnderlayIP = true
		}
		if rule["outbound"] == "steer-route-direct" && reflect.DeepEqual(rule["domain"], wantDomains) {
			foundUnderlayDomain = true
		}
	}
	if !foundUnderlayIP || !foundUnderlayDomain {
		t.Fatalf("expected underlay IP and domain direct route rules (ip=%v, domain=%v) in %#v", foundUnderlayIP, foundUnderlayDomain, routeRules)
	}
}

func TestCompileAutoLocalECHDowngrade(t *testing.T) {
	intent := representativeIntent()
	// Default rule is direct; proxy rule has domain_match != default -> should downgrade ECH.
	// Add a CN direct rule and a secondary proxy rule to verify selective downgrade.
	intent.Routes = append(intent.Routes, model.Route{ID: "proxy_jp", Enabled: true, Kind: "single", Node: "node1"})
	intent.Rules = []model.Rule{
		{ID: "cn_rule", Enabled: true, Route: "direct", DNSProfile: "direct_dns", DomainMatch: []string{"geosite:cn", "domain:lan"}},
		{ID: "jp_rule", Enabled: true, Route: "proxy_jp", DNSProfile: "proxy_dns", DomainMatch: []string{"domain:jp.example.com", "geosite:jp"}},
		{ID: "default_rule", Enabled: true, Default: true, Route: "proxy", DNSProfile: "proxy_dns"},
	}

	out := Compile(intent, testOptions())
	dnsRules := out.SingBox["dns"].(map[string]any)["rules"].([]any)
	encoded, _ := json.Marshal(dnsRules)
	text := string(encoded)

	// cn_rule matches geosite:cn + domain:lan -> must NOT downgrade ECH.
	// jp_rule routes to proxy_jp != default (proxy) and is non-CN -> MUST downgrade ECH before its route rule.
	if !strings.Contains(text, `"query_type":["HTTPS"]`) || !strings.Contains(text, `"action":"predefined"`) || !strings.Contains(text, `"rcode":"NOERROR"`) {
		t.Fatalf("expected ECH HTTPS predefined NOERROR rule for jp_rule, got: %s", text)
	}
	echIdx, jpRouteIdx := -1, -1
	for i, raw := range dnsRules {
		b, _ := json.Marshal(raw)
		s := string(b)
		if strings.Contains(s, "geosite-cn") && strings.Contains(s, "HTTPS") {
			t.Fatalf("CN/LAN rule must not have ECH downgraded: %s", s)
		}
		if strings.Contains(s, "jp.example.com") {
			if strings.Contains(s, `"action":"predefined"`) && echIdx < 0 {
				echIdx = i
			}
			if strings.Contains(s, `"action":"route"`) && jpRouteIdx < 0 {
				jpRouteIdx = i
			}
		}
	}
	if echIdx < 0 || jpRouteIdx < 0 || echIdx >= jpRouteIdx {
		t.Fatalf("ECH downgrade (idx=%d) must precede DNS route rule (idx=%d): %s", echIdx, jpRouteIdx, text)
	}
}

func TestCompileRouteFailoverAndUDPNode(t *testing.T) {
	intent := representativeIntent()
	backup := intent.Nodes[0]
	backup.ID = "node2"
	backup.Server = "backup.example.com"
	udpNode := intent.Nodes[0]
	udpNode.ID = "node_udp"
	udpNode.Type = "tuic"
	udpNode.Server = "udp.example.com"
	udpNode.UUID = "11111111-1111-4111-8111-111111111111"
	udpNode.TLSServerName = "udp.example.com"
	intent.Nodes = append(intent.Nodes, backup, udpNode)

	for i := range intent.Routes {
		if intent.Routes[i].ID == "proxy" {
			intent.Routes[i].Node = ""
			intent.Routes[i].Nodes = []string{"node1", "node2"}
			intent.Routes[i].UDPNode = "node_udp"
		}
	}

	out := Compile(intent, testOptions())
	outbounds := out.SingBox["outbounds"].([]any)
	wantMembers := []string{"steer-route-proxy-node-node1", "steer-route-proxy-node-node2"}
	wantSelectorOutbounds := append(append([]string{}, wantMembers...), "steer-route-proxy-auto")
	foundSelector, foundURLTest, foundUDP := false, false, false
	for _, raw := range outbounds {
		ob := raw.(map[string]any)
		if ob["tag"] == "steer-route-proxy" && ob["type"] == "selector" {
			if reflect.DeepEqual(ob["outbounds"], wantSelectorOutbounds) &&
				ob["default"] == wantMembers[0] &&
				ob["interrupt_exist_connections"] == false {
				foundSelector = true
			}
		}
		if ob["tag"] == "steer-route-proxy-auto" && ob["type"] == "urltest" {
			if reflect.DeepEqual(ob["outbounds"], wantMembers) &&
				ob["interval"] == "3m" &&
				ob["tolerance"] == 50 &&
				ob["url"] == intent.Main.ProbeProxyURL {
				foundURLTest = true
			}
		}
		if ob["tag"] == "steer-route-proxy-udp" && ob["type"] == "tuic" {
			foundUDP = true
		}
	}
	if !foundSelector {
		t.Fatalf("expected selector outbound for multi-node route: %#v", outbounds)
	}
	if !foundURLTest {
		t.Fatalf("expected urltest (-auto) outbound for multi-node route: %#v", outbounds)
	}
	if !foundUDP {
		t.Fatalf("expected dedicated UDP outbound for route.udp_node: %#v", outbounds)
	}

	routeRules, _ := json.Marshal(out.SingBox["route"].(map[string]any)["rules"])
	if !strings.Contains(string(routeRules), `"outbound":"steer-route-proxy-udp"`) {
		t.Fatalf("expected UDP route rule targeting steer-route-proxy-udp: %s", routeRules)
	}
}
