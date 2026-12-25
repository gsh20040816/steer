// SPDX-License-Identifier: GPL-3.0-or-later
package compiler

import (
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"

	model "github.com/steer-org/steer/go/internal/intent"
	"github.com/steer-org/steer/go/internal/sources"
)

func representativeIntent() model.Intent {
	return model.Intent{
		Main: model.Main{ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://www.baidu.com/", ProbeProxyURL: "https://www.google.com/generate_204", SpeedtestProxyURL: "https://speed.cloudflare.com/__down?bytes=1000000",
			DNSCacheCapacity: 4096, DNSCachePersist: true, DNSOptimisticCache: true},
		Bootstrap:    model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes:        []model.Node{{ID: "node", Enabled: true, Type: "vless", Server: "node.example", ServerPort: 443, NodeCredentials: model.NodeCredentials{UUID: "00000000-0000-4000-8000-000000000001"}, NodeTransport: model.NodeTransport{Flow: "xtls-rprx-vision", PacketEncoding: "xudp"}, NodeTLS: model.NodeTLS{TLSServerName: "www.example.com", RealityPublicKey: "fixture", RealityShortID: "0123456789abcdef", UTLSFingerprint: "chrome"}}},
		Routes:       []model.Route{{ID: "direct", Enabled: true, Kind: "direct"}, {ID: "proxy", Enabled: true, Kind: "single", Node: "node"}, {ID: "block", Enabled: true, Kind: "block"}},
		DNSProfiles:  []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "https", Server: "1.1.1.1", ServerPort: 443, TLSServerName: "one.one.one.one", Path: "/dns-query"}},
		LocalProxies: []model.LocalProxy{{ID: "local", Enabled: true, Protocol: "mixed", Listen: "127.0.0.1", ListenPort: 1090}},
		Rules: []model.Rule{
			{ID: "mac", Enabled: true, DNSProfile: "public", Route: "direct", SourceMACAddress: []string{"02:00:00:00:00:10"}},
			{ID: "service", Enabled: true, DNSProfile: "public", Route: "proxy", DomainMatch: []string{"domain:example.com", "geosite:category-example"}, Network: []string{"udp"}, Protocol: []string{"quic"}, Port: []int{443}},
			{ID: "local_rule", Enabled: true, DNSProfile: "public", Route: "proxy", Inbound: []string{"local"}},
			{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "direct"},
		},
	}
}

func testOptions() Options {
	return Options{StateDirectory: "/var/lib/steer", Target: Target{
		Inbounds: []any{
			map[string]any{"type": "tun", "tag": "steer-tun", "address": []string{"198.18.0.1/30", "fdfe:dcba:9876::1/126"}, "dns_mode": "disabled", "auto_route": true, "auto_redirect": true},
			map[string]any{"type": "direct", "tag": "steer-dns", "listen": "::", "listen_port": 1053},
		},
		DNSInboundTags:       []string{"steer-dns"},
		SniffInboundTags:     []string{"steer-tun"},
		RequiredCapabilities: []string{"tun", "auto_route", "auto_redirect"},
	}}
}

func TestLocalGeoUsesNoRemoteUpdater(t *testing.T) {
	opts := testOptions()
	opts.GeoDataDirectory = "/seed"
	opts.Target.LocalGeoDirectory = opts.GeoDataDirectory
	v := representativeIntent()
	v.RuleSets = []model.RuleSet{
		{ID: "s", Enabled: true, Name: "geoip:cn", Format: "binary", URL: sources.GeoRules + "/steer-geoip-cn.srs", SourceSubscription: "sub"},
		{ID: "custom", Enabled: true, Name: "geoip:cn", Format: "binary", URL: "https://example.org/user.srs", SourceSubscription: "sub"},
	}
	v.Rules[1].RuleSet = []string{"s", "custom"}
	sets := Compile(v, opts).SingBox["route"].(map[string]any)["rule_set"].([]any)
	if len(sets) != 3 {
		t.Fatalf("sets: %#v", sets)
	}
	for _, item := range sets {
		set := item.(map[string]any)
		if set["tag"] == ruleSetTag("custom") {
			if set["url"] != "https://example.org/user.srs" {
				t.Fatalf("custom set changed: %#v", set)
			}
		} else if set["type"] != "local" || set["url"] != nil || !strings.HasPrefix(set["path"].(string), "/seed/rules/") {
			t.Fatalf("unexpected Geo update: %#v", set)
		}
	}
}

func TestCompilePathIsolationAndProjection(t *testing.T) {
	bundle := Compile(representativeIntent(), testOptions())
	dns := bundle.SingBox["dns"].(map[string]any)
	if len(dns["servers"].([]any)) != 3 {
		t.Fatalf("DNS paths are not isolated by route: %#v", dns["servers"])
	}
	if _, exists := dns["independent_cache"]; exists || dns["optimistic"] != true {
		t.Fatalf("sing-box 1.14 DNS cache options are wrong: %#v", dns)
	}
	route := bundle.SingBox["route"].(map[string]any)
	sets := route["rule_set"].([]any)
	if len(sets) != 1 {
		t.Fatalf("Geo rule-sets were not grouped: %#v", sets)
	}
	remote := sets[0].(map[string]any)
	if remote["type"] != "remote" || remote["url"] != sources.GeoRules+"/{tag}.srs" || remote["initial_path"] != "/usr/share/steer/geodata-seed/rules/{tag}.srs" {
		t.Fatalf("unexpected remote Geo rule-set: %#v", remote)
	}
	cache := bundle.SingBox["experimental"].(map[string]any)["cache_file"].(map[string]any)
	if cache["path"] != "/var/lib/steer/cache.db" || cache["store_dns"] != true {
		t.Fatalf("unexpected persistent cache: %#v", cache)
	}
	if _, hasStoreSelected := cache["store_selected"]; hasStoreSelected {
		t.Fatalf("sing-box 1.14 rejects unsupported store_selected field: %#v", cache)
	}
	dnsRules := dns["rules"].([]any)
	routeRules := route["rules"].([]any)
	encodedDNS, _ := json.Marshal(dnsRules)
	encodedRoute, _ := json.Marshal(routeRules)
	if strings.Contains(string(encodedDNS), `"port":`) || !strings.Contains(string(encodedRoute), `"port":[443]`) {
		t.Fatalf("DNS and Route projections diverged incorrectly\nDNS=%s\nRoute=%s", encodedDNS, encodedRoute)
	}
	if !strings.Contains(string(encodedDNS), "steer-dns-public-via-proxy") {
		t.Fatalf("proxy DNS path missing: %s", encodedDNS)
	}
	if strings.Contains(string(encodedDNS), `"strategy"`) {
		t.Fatalf("DNS rules retained the deprecated route-action strategy: %s", encodedDNS)
	}
}

func TestDNSQueryRouteFollowsBusinessUnlessOverridden(t *testing.T) {
	intent := representativeIntent()
	intent.Rules = intent.Rules[3:]
	intent.Rules[0].Route = "proxy"
	intent.DNSProfiles[0].Server = "9.9.9.9"
	opts := testOptions()
	follow := Compile(intent, opts)
	if slices.Contains(follow.Underlay.IPv4, "9.9.9.9") {
		t.Fatalf("proxied DNS server bypasses the tunnel: %v", follow.Underlay)
	}
	compiled := follow.SingBox["dns"].(map[string]any)
	find := func(dns map[string]any, tag string) map[string]any {
		for _, raw := range dns["servers"].([]any) {
			server := raw.(map[string]any)
			serverTag, _ := server["tag"].(string)
			if serverTag == tag || strings.HasPrefix(serverTag, tag+"-pool-") {
				return server
			}
		}
		return nil
	}
	proxyPath := dnsPathTag("public", "proxy")
	if server := find(compiled, proxyPath); server == nil || server["detour"] != routeTag("proxy") {
		t.Fatalf("default DNS lost business route: %#v", server)
	}
	intent.DNSProfiles[0].QueryRoute = "direct"
	direct := Compile(intent, opts)
	if !slices.Contains(direct.Underlay.IPv4, "9.9.9.9") {
		t.Fatalf("explicit direct DNS server missing from underlay: %v", direct.Underlay)
	}
	compiled = direct.SingBox["dns"].(map[string]any)
	if server := find(compiled, proxyPath); server == nil || server["detour"] != nil {
		t.Fatalf("explicit direct ignored: %#v", server)
	}
	intent.Main.DNSGroups = []model.DNSGroup{{
		Profile: "public", Route: "proxy", Members: []string{"public"}, Strategy: "manual",
	}}
	compiled = Compile(intent, opts).SingBox["dns"].(map[string]any)
	server := find(compiled, proxyPath)
	if server == nil || server["detour"] != routeTag("proxy") {
		t.Fatalf("explicit follow-business DNS group lost its proxy detour: %#v", server)
	}
}

func TestCompileLocalProxyDomainsUseRuleDNSProfile(t *testing.T) {
	for _, protocol := range []string{"socks", "http", "mixed"} {
		for _, routeID := range []string{"direct", "proxy"} {
			t.Run(protocol+"_via_"+routeID, func(t *testing.T) {
				intent := representativeIntent()
				intent.DNSProfiles[0].QueryRoute = "direct"
				intent.LocalProxies[0].Protocol = protocol
				intent.Rules = []model.Rule{
					{ID: "local_rule", Enabled: true, DNSProfile: "public", Route: routeID, Inbound: []string{"local"}},
					{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "direct"},
				}

				bundle := Compile(intent, testOptions())
				assertLocalProxyInboundProtocol(t, bundle, protocol)
				assertLocalProxyResolveOrder(t, bundle, routeID)
				assertLocalProxyDNSPath(t, bundle, routeID, "direct")
			})
		}
	}
}

func assertLocalProxyInboundProtocol(t *testing.T, bundle Output, protocol string) {
	t.Helper()
	for _, raw := range bundle.SingBox["inbounds"].([]any) {
		inbound := raw.(map[string]any)
		if inbound["tag"] == "steer-local-local" {
			if inbound["type"] != protocol {
				t.Fatalf("local proxy protocol changed: %#v", inbound)
			}
			return
		}
	}
	t.Fatal("compiled local proxy inbound is missing")
}

func assertLocalProxyResolveOrder(t *testing.T, bundle Output, routeID string) {
	t.Helper()
	rules := bundle.SingBox["route"].(map[string]any)["rules"].([]any)
	sniffIndex, resolveIndex, routeIndex, resolveCount := -1, -1, -1, 0
	for index, raw := range rules {
		rule := raw.(map[string]any)
		switch rule["action"] {
		case "sniff":
			if reflect.DeepEqual(rule["inbound"], []string{"steer-tun", "steer-local-local"}) {
				sniffIndex = index
			}
		case "resolve":
			resolveCount++
			resolveIndex = index
			if !reflect.DeepEqual(rule["inbound"], []string{"steer-tun", "steer-local-local"}) {
				t.Fatalf("resolve is not restricted to sniffed inbounds: %#v", rule)
			}
			if _, exists := rule["server"]; exists {
				t.Fatalf("resolve bypasses DNS routing instead of selecting a rule DNS Profile: %#v", rule)
			}
		case "route":
			if rule["outbound"] == routeTag(routeID) && reflect.DeepEqual(rule["inbound"], []string{"steer-local-local"}) {
				routeIndex = index
			}
		}
	}
	if resolveCount != 1 {
		t.Fatalf("expected one native resolve action, got %d: %#v", resolveCount, rules)
	}
	if sniffIndex < 0 || resolveIndex != sniffIndex+1 || routeIndex <= resolveIndex {
		t.Fatalf("local proxy must sniff, resolve through DNS rules, then route: %#v", rules)
	}
}

func assertLocalProxyDNSPath(t *testing.T, bundle Output, routeID, queryRoute string) {
	t.Helper()
	expectedTag := dnsPathTag("public", routeID)
	dns := bundle.SingBox["dns"].(map[string]any)
	matchedRule := false
	for _, raw := range dns["rules"].([]any) {
		rule := raw.(map[string]any)
		if reflect.DeepEqual(rule["inbound"], []string{"steer-local-local"}) {
			if rule["action"] != "route" || rule["server"] != expectedTag {
				t.Fatalf("local proxy DNS rule selected the wrong path: %#v", rule)
			}
			matchedRule = true
		}
	}
	if !matchedRule {
		t.Fatal("local proxy DNS rule is missing")
	}

	matchedServer := false
	for _, raw := range dns["servers"].([]any) {
		server := raw.(map[string]any)
		if server["tag"] != expectedTag {
			continue
		}
		matchedServer = true
		if queryRoute != "direct" && server["detour"] != routeTag(queryRoute) {
			t.Fatalf("DNS path lost its explicit query route: %#v", server)
		}
		if queryRoute == "direct" {
			if _, exists := server["detour"]; exists {
				t.Fatalf("direct DNS query unexpectedly has a detour: %#v", server)
			}
		}
	}
	if !matchedServer {
		t.Fatalf("DNS server path %q is missing: %#v", expectedTag, dns["servers"])
	}
}

func TestCompileUsesStrategyOnlyForInternalDomainResolution(t *testing.T) {
	intent := representativeIntent()
	intent.Bootstrap.Strategy = "prefer_ipv6"
	intent.DNSProfiles = append(intent.DNSProfiles, model.DNSProfile{
		ID: "hostname", Enabled: true, Protocol: "udp", Server: "resolver.example",
		ServerPort: 53,
	})
	intent.Rules = append(intent.Rules[:len(intent.Rules)-1],
		model.Rule{ID: "hostname", Enabled: true, DNSProfile: "hostname", Route: "direct", DomainMatch: []string{"domain:resolver.test"}},
		intent.Rules[len(intent.Rules)-1],
	)
	bundle := Compile(intent, testOptions())
	dns := bundle.SingBox["dns"].(map[string]any)
	if dns["strategy"] != nil {
		t.Fatalf("client DNS unexpectedly received a global address strategy: %#v", dns)
	}
	defaultResolver := bundle.SingBox["route"].(map[string]any)["default_domain_resolver"].(map[string]any)
	if defaultResolver["strategy"] != "prefer_ipv6" {
		t.Fatalf("route domain resolver lost bootstrap strategy: %#v", defaultResolver)
	}
	for _, raw := range dns["rules"].([]any) {
		if rule := raw.(map[string]any); rule["strategy"] != nil {
			t.Fatalf("DNS rule retained deprecated per-query strategy: %#v", rule)
		}
	}
	foundResolver := false
	for _, raw := range dns["servers"].([]any) {
		server := raw.(map[string]any)
		if server["tag"] != "steer-dns-hostname-via-direct" {
			continue
		}
		resolver := server["domain_resolver"].(map[string]any)
		if resolver["strategy"] != "prefer_ipv6" {
			t.Fatalf("DNS server domain resolver lost its independent strategy: %#v", server)
		}
		foundResolver = true
	}
	if !foundResolver {
		t.Fatal("hostname DNS server path was not compiled")
	}
}

func TestCompileNativeMACRulesAndNoForbiddenFeatures(t *testing.T) {
	bundle := Compile(representativeIntent(), testOptions())
	encoded, _ := json.Marshal(bundle.SingBox)
	text := string(encoded)
	for _, forbidden := range []string{"fakeip", "udp/443", "smartdns", "serve_expired", "steer-mac-tproxy", "steer-mac-dns"} {
		if strings.Contains(strings.ToLower(text), forbidden) {
			t.Fatalf("forbidden feature %q in %s", forbidden, text)
		}
	}
	if !strings.Contains(text, `"auto_redirect":true`) || !strings.Contains(text, `"auto_route":true`) {
		t.Fatalf("TUN main path missing: %s", text)
	}
	if !strings.Contains(text, `"address":["198.18.0.1/30","fdfe:dcba:9876::1/126"]`) {
		t.Fatalf("unexpected TUN addresses: %s", text)
	}
	dnsRules, _ := json.Marshal(bundle.SingBox["dns"].(map[string]any)["rules"])
	routeRules, _ := json.Marshal(bundle.SingBox["route"].(map[string]any)["rules"])
	for name, rules := range map[string][]byte{"DNS": dnsRules, "Route": routeRules} {
		if !strings.Contains(string(rules), `"source_mac_address":["02:00:00:00:00:10"]`) {
			t.Fatalf("%s rules do not use sing-box 1.14 native source MAC matching: %s", name, rules)
		}
	}
}

func TestCompileOmitsBypassRulesAndPreservesICMPRouting(t *testing.T) {
	bundle := Compile(representativeIntent(), testOptions())
	encoded, _ := json.Marshal(bundle.SingBox["route"].(map[string]any)["rules"])
	text := string(encoded)
	if strings.Contains(text, `"action":"bypass"`) {
		t.Fatalf("compiled sing-box rules must not emit NFQUEUE bypass rules: %s", text)
	}
	if strings.Contains(text, `"icmp"`) {
		t.Fatalf("compiled sing-box rules must omit ICMP rules when ICMPDirectFallback is false: %s", text)
	}

	opts := testOptions()
	opts.Target.ICMPDirectFallback = true
	intent := representativeIntent()
	intent.WireGuardTunnels = []model.WireGuardTunnel{{
		ID: "wg0", Enabled: true, Address: []string{"10.90.0.1/32"},
		PrivateKey: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
		Peers:      []model.WireGuardPeer{{Server: "192.0.2.1", ServerPort: 51820, PublicKey: "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=", AllowedIPs: []string{"10.90.0.0/24"}}},
	}}
	intent.Routes = append(intent.Routes, model.Route{ID: "wg", Enabled: true, Kind: "wireguard", Tunnel: "wg0"})
	intent.Rules = []model.Rule{
		{ID: "mac", Enabled: true, DNSProfile: "public", Route: "direct", SourceMACAddress: []string{"02:00:00:00:00:10"}},
		{ID: "wg_rule", Enabled: true, DNSProfile: "public", Route: "wg", AllowedIPs: true},
		{ID: "block_rule", Enabled: true, DNSProfile: "public", Route: "block", IPMatch: []string{"203.0.113.0/24"}},
		{ID: "service", Enabled: true, DNSProfile: "public", Route: "proxy", DomainMatch: []string{"domain:example.com"}, Network: []string{"udp"}, Port: []int{443}},
		{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "proxy"},
	}

	icmpBundle := Compile(intent, opts)
	rules := icmpBundle.SingBox["route"].(map[string]any)["rules"].([]any)
	icmpEnd := icmpIndex(rules)
	if icmpEnd < 3 || icmpEnd >= sniffIndex(rules) {
		t.Fatalf("ICMP rules must precede sniff/resolve/proxy rules: %#v", rules)
	}
	// Expected L3 ICMP sequence right before the unconditional ICMP fallback:
	// mac(direct) -> wg_rule(wireguard) -> block_rule(reject) -> fallback(direct)
	macICMP := rules[icmpEnd-3].(map[string]any)
	wgICMP := rules[icmpEnd-2].(map[string]any)
	blockICMP := rules[icmpEnd-1].(map[string]any)
	fallbackICMP := rules[icmpEnd].(map[string]any)
	if macICMP["outbound"] != "steer-route-direct" || !strings.Contains(string(mustJSON(macICMP)), `"02:00:00:00:00:10"`) || !strings.Contains(string(mustJSON(macICMP)), `"icmp"`) {
		t.Fatalf("L3 direct rule before WireGuard lost order/predicate: %#v", macICMP)
	}
	if wgICMP["outbound"] != "steer-route-wg" || !strings.Contains(string(mustJSON(wgICMP)), `"10.90.0.0/24"`) || !strings.Contains(string(mustJSON(wgICMP)), `"icmp"`) {
		t.Fatalf("WireGuard ICMP rule must route via WireGuard: %#v", wgICMP)
	}
	if blockICMP["action"] != "reject" || !strings.Contains(string(mustJSON(blockICMP)), `"203.0.113.0/24"`) || !strings.Contains(string(mustJSON(blockICMP)), `"icmp"`) {
		t.Fatalf("Block ICMP rule must reject: %#v", blockICMP)
	}
	if fallbackICMP["action"] != "route" || fallbackICMP["outbound"] != "steer-route-direct" || !reflect.DeepEqual(fallbackICMP["network"], []string{"icmp"}) {
		t.Fatalf("Proxy-default ICMP fallback must route Direct: %#v", fallbackICMP)
	}
}

func TestCompileKeepsDedicatedDNSHijackBoundary(t *testing.T) {
	bundle := Compile(representativeIntent(), testOptions())
	route := bundle.SingBox["route"].(map[string]any)
	rules := route["rules"].([]any)
	first := rules[0].(map[string]any)
	if first["action"] != "hijack-dns" {
		t.Fatalf("DNS capture boundary lost: %#v", first)
	}
	inbounds := first["inbound"].([]string)
	if len(inbounds) != 1 || inbounds[0] != "steer-dns" {
		t.Fatalf("hijack-dns is not restricted to the dedicated DNS inbound: %#v", first)
	}
	if strings.Contains(string(mustJSON(first)), "steer-tun") {
		t.Fatalf("general TUN inbound was connected directly to hijack-dns: %#v", first)
	}
}

func TestCompileTUNPort53DNSCaptureIsExplicit(t *testing.T) {
	options := testOptions()
	options.Target.DNSInboundTags = nil
	options.Target.DNSCapture = DNSCapture{Mode: DNSCaptureTUNPort53Hijack, InboundTags: []string{"steer-tun"}}
	bundle := Compile(representativeIntent(), options)
	rules := bundle.SingBox["route"].(map[string]any)["rules"].([]any)
	first := rules[0].(map[string]any)
	if first["action"] != "hijack-dns" || !reflect.DeepEqual(first["port"], []uint16{53}) || !reflect.DeepEqual(first["network"], []string{"tcp", "udp"}) {
		t.Fatalf("TUN port-53 capture was not explicit: %#v", first)
	}
	if _, exists := first["source_port"]; exists {
		t.Fatalf("TUN DNS capture matched the reusable source port instead of destination port 53: %#v", first)
	}
}

func TestCompileDNSCaptureNoneDoesNotInventHijack(t *testing.T) {
	options := testOptions()
	options.Target.DNSInboundTags = nil
	options.Target.DNSCapture = DNSCapture{Mode: DNSCaptureNone, InboundTags: []string{"steer-dns"}, TUNInboundTags: []string{"steer-tun"}}
	bundle := Compile(representativeIntent(), options)
	rules := bundle.SingBox["route"].(map[string]any)["rules"].([]any)
	if strings.Contains(string(mustJSON(rules)), `"action":"hijack-dns"`) {
		t.Fatalf("DNS capture none emitted hijack-dns: %#v", rules)
	}
}

func mustJSON(value any) []byte {
	encoded, err := json.Marshal(value)
	if err != nil {
		panic(err)
	}
	return encoded
}

func TestCompileDirectDNSWithoutDetourAndBlockAsReject(t *testing.T) {
	intent := representativeIntent()
	intent.DNSProfiles[0].QueryRoute = "proxy"
	intent.Main.DNSGroups = []model.DNSGroup{{Profile: "public", Route: "direct", Members: []string{"public"}, Strategy: "manual", Exit: "direct"}}
	blockRule := model.Rule{ID: "blocked", Enabled: true, DNSProfile: "public", Route: "block", DomainMatch: []string{"domain:blocked.example"}}
	intent.Rules = append(intent.Rules[:len(intent.Rules)-1], blockRule, intent.Rules[len(intent.Rules)-1])
	bundle := Compile(intent, testOptions())
	dns := bundle.SingBox["dns"].(map[string]any)
	servers, _ := json.Marshal(dns["servers"])
	if strings.Contains(string(servers), `"tag":"steer-dns-bootstrap","detour"`) || strings.Contains(string(servers), `"tag":"steer-dns-public-via-direct","detour"`) {
		t.Fatalf("direct DNS transport has an invalid direct detour: %s", servers)
	}
	if !strings.Contains(string(servers), `"detour":"steer-route-proxy"`) {
		t.Fatalf("proxy DNS transport lost its fixed route: %s", servers)
	}
	rules, _ := json.Marshal(dns["rules"])
	if !strings.Contains(string(rules), `"domain_suffix":["blocked.example"],"action":"reject"`) && !strings.Contains(string(rules), `"action":"reject","domain_suffix":["blocked.example"]`) {
		t.Fatalf("block DNS projection is not a reject action: %s", rules)
	}
	routeRules, _ := json.Marshal(bundle.SingBox["route"].(map[string]any)["rules"])
	if !strings.Contains(string(routeRules), `"domain_suffix":["blocked.example"],"action":"reject"`) && !strings.Contains(string(routeRules), `"action":"reject","domain_suffix":["blocked.example"]`) {
		t.Fatalf("block traffic projection is not a reject action: %s", routeRules)
	}
	outbounds, _ := json.Marshal(bundle.SingBox["outbounds"])
	if strings.Contains(string(outbounds), `"type":"block"`) || strings.Contains(string(outbounds), `"tag":"steer-route-block"`) {
		t.Fatalf("deprecated block outbound was emitted: %s", outbounds)
	}
}

func TestCompileRejectDoesNotWidenDNSProjection(t *testing.T) {
	testCases := []struct {
		name          string
		connectionSet func(*model.Rule)
		expectedRoute string
	}{
		{name: "port", connectionSet: func(rule *model.Rule) { rule.Port = []int{8443} }, expectedRoute: `"port":[8443]`},
		{name: "port_range", connectionSet: func(rule *model.Rule) { rule.PortRange = []string{"30000:31000"} }, expectedRoute: `"port_range":["30000:31000"]`},
		{name: "port_and_port_range", connectionSet: func(rule *model.Rule) {
			rule.Port = []int{3075}
			rule.PortRange = []string{"30000:31000"}
		}, expectedRoute: `"mode":"or","rules":[{"port":[3075]},{"port_range":["30000:31000"]}]`},
		{name: "protocol", connectionSet: func(rule *model.Rule) { rule.Protocol = []string{"tls"} }, expectedRoute: `"protocol":["tls"]`},
		{name: "network", connectionSet: func(rule *model.Rule) { rule.Network = []string{"tcp"} }, expectedRoute: `"network":["tcp"]`},
		{name: "ip_match", connectionSet: func(rule *model.Rule) { rule.IPMatch = []string{"203.0.113.0/24"} }, expectedRoute: `"ip_cidr":["203.0.113.0/24"]`},
		{name: "geoip", connectionSet: func(rule *model.Rule) { rule.IPMatch = []string{"geoip:private"} }, expectedRoute: `"rule_set":["steer-geoip-private"]`},
	}
	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			intent := representativeIntent()
			blockRule := model.Rule{
				ID: "conditional_block", Enabled: true, DNSProfile: "public", Route: "block",
				DomainMatch: []string{"domain:conditional-block.example"},
			}
			testCase.connectionSet(&blockRule)
			intent.Rules = append(intent.Rules[:len(intent.Rules)-1], blockRule, intent.Rules[len(intent.Rules)-1])

			bundle := Compile(intent, testOptions())
			dnsRules := string(mustJSON(bundle.SingBox["dns"].(map[string]any)["rules"]))
			if strings.Contains(dnsRules, "conditional-block.example") {
				t.Fatalf("conditional reject widened into a DNS reject: %s", dnsRules)
			}

			var compiledRoute string
			for _, raw := range bundle.SingBox["route"].(map[string]any)["rules"].([]any) {
				routeRule := raw.(map[string]any)
				encoded := string(mustJSON(routeRule))
				if routeRule["action"] == "reject" && strings.Contains(encoded, "conditional-block.example") {
					compiledRoute = encoded
					break
				}
			}
			if compiledRoute == "" || !strings.Contains(compiledRoute, testCase.expectedRoute) {
				t.Fatalf("connection-stage reject lost its exact match: %s", compiledRoute)
			}
		})
	}
}

func TestCompileSourceConnectionRuleDoesNotWidenDNSProjection(t *testing.T) {
	intent := representativeIntent()
	intent.Rules = append([]model.Rule{
		{
			ID: "bt_mac_only", Enabled: true, DNSProfile: "public", Route: "direct",
			SourceMACAddress: []string{"02:00:00:00:00:11"},
		},
		{
			ID: "fh4_mac_ports", Enabled: true, DNSProfile: "public", Route: "direct",
			SourceMACAddress: []string{"34:5A:60:C7:66:B8"},
			Network:          []string{"udp"},
			Port:             []int{3075},
			PortRange:        []string{"30000:31000"},
		},
	}, intent.Rules...)

	bundle := Compile(intent, testOptions())
	dnsRules := string(mustJSON(bundle.SingBox["dns"].(map[string]any)["rules"]))
	if !strings.Contains(dnsRules, "02:00:00:00:00:11") {
		t.Fatalf("device-wide MAC rule lost its DNS projection: %s", dnsRules)
	}
	if strings.Contains(dnsRules, "34:5a:60:c7:66:b8") {
		t.Fatalf("port-scoped MAC rule widened into a device-wide DNS rule: %s", dnsRules)
	}
}

func TestCompileDefaultBlockAsFinalRejectRule(t *testing.T) {
	intent := representativeIntent()
	intent.Rules[len(intent.Rules)-1].Route = "block"
	bundle := Compile(intent, testOptions())
	route := bundle.SingBox["route"].(map[string]any)
	rules := route["rules"].([]any)
	last := rules[len(rules)-1].(map[string]any)
	if !reflect.DeepEqual(last, map[string]any{"action": "reject"}) {
		t.Fatalf("default Block did not become a final reject action: %#v", rules)
	}
	if route["final"] != "steer-route-direct" {
		t.Fatalf("unreachable sing-box final must reference the valid Direct outbound: %#v", route)
	}
	dnsRules := bundle.SingBox["dns"].(map[string]any)["rules"].([]any)
	if !reflect.DeepEqual(dnsRules[len(dnsRules)-1], map[string]any{"action": "reject"}) {
		t.Fatalf("default Block DNS did not become a final reject action: %#v", dnsRules)
	}
}

func TestCompileIsDeterministic(t *testing.T) {
	first := Compile(representativeIntent(), testOptions())
	second := Compile(representativeIntent(), testOptions())
	if !reflect.DeepEqual(first, second) {
		t.Fatal("same intent produced different bundle")
	}
}

func TestRuntimeDigestIgnoresInventoryOnlyChanges(t *testing.T) {
	base := representativeIntent()
	first := Compile(base, testOptions())

	inventoryOnly := base
	inventoryOnly.Subscriptions = []model.Subscription{{ID: "feed", Enabled: true, URL: "https://feed.example/sub"}}
	inventoryOnly.Nodes = append(append([]model.Node{}, base.Nodes...), model.Node{
		ID: "unused", Enabled: true, Type: "socks", Server: "unused.example", ServerPort: 1080,
	})
	second := Compile(inventoryOnly, testOptions())
	if first.IntentDigest == second.IntentDigest {
		t.Fatal("canonical digest did not include subscription inventory")
	}
	if first.RuntimeDigest != second.RuntimeDigest {
		t.Fatalf("inventory-only change altered runtime digest: %s != %s", first.RuntimeDigest, second.RuntimeDigest)
	}

	runtimeChange := base
	runtimeChange.Main.LogLevel = "info"
	third := Compile(runtimeChange, testOptions())
	if first.RuntimeDigest == third.RuntimeDigest {
		t.Fatal("runtime-affecting change did not alter runtime digest")
	}

	probeChange := base
	probeChange.Main.ProbeDirectURL = "https://new-probe.example/"
	fourth := Compile(probeChange, testOptions())
	if first.RuntimeDigest == fourth.RuntimeDigest {
		t.Fatal("active probe change did not alter runtime digest")
	}
}

func TestRuntimeDigestIsIndependentOfContainerDirectories(t *testing.T) {
	base := representativeIntent()

	hostOpts := testOptions()
	hostOpts.StateDirectory = "/Users/example/Library/Group Containers/group.example.steer/Library/Application Support/Steer/state"
	hostOpts.GeoDataDirectory = "/Users/example/Library/Group Containers/group.example.steer/Library/Application Support/Steer/geodata-seed"
	hostOpts.Target.LocalGeoDirectory = hostOpts.GeoDataDirectory

	extOpts := testOptions()
	extOpts.StateDirectory = "/var/root/Library/Application Support/Steer-501/runtime/state"
	extOpts.GeoDataDirectory = "/var/root/Library/Application Support/Steer-501/runtime/geodata-seed"
	extOpts.Target.LocalGeoDirectory = extOpts.GeoDataDirectory

	hostBundle := Compile(base, hostOpts)
	extBundle := Compile(base, extOpts)

	if hostBundle.RuntimeDigest != extBundle.RuntimeDigest {
		t.Fatalf("container paths altered runtime digest: host=%s ext=%s", hostBundle.RuntimeDigest, extBundle.RuntimeDigest)
	}

	// Verify round-tripping sing-box.json (as readNERuntimeStatus does) matches too.
	raw, err := json.Marshal(extBundle.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(raw, &parsed); err != nil {
		t.Fatal(err)
	}
	if got := RuntimeDigest(base, parsed); got != hostBundle.RuntimeDigest {
		t.Fatalf("unmarshaled extension sing-box runtime digest mismatch: got=%s want=%s", got, hostBundle.RuntimeDigest)
	}

	// Ensure normalization never mutates compiled SingBox paths.
	cachePath := hostBundle.SingBox["experimental"].(map[string]any)["cache_file"].(map[string]any)["path"].(string)
	if cachePath != hostOpts.StateDirectory+"/cache.db" {
		t.Fatalf("Compile mutated cache_file path: %q", cachePath)
	}
	ruleSets := hostBundle.SingBox["route"].(map[string]any)["rule_set"].([]any)
	firstPath := ruleSets[0].(map[string]any)["path"].(string)
	if !strings.HasPrefix(firstPath, hostOpts.GeoDataDirectory+"/rules/") {
		t.Fatalf("Compile mutated rule_set path: %q", firstPath)
	}
}

func TestCompileRoutePrivateOutboundsAndDetour(t *testing.T) {
	intent := representativeIntent()
	intent.Routes = append(intent.Routes, model.Route{ID: "chained", Enabled: true, Kind: "single", Node: "node", Detour: "proxy"})
	bundle := Compile(intent, testOptions())
	outbounds := bundle.SingBox["outbounds"].([]any)
	var proxy, chained map[string]any
	for _, raw := range outbounds {
		outbound := raw.(map[string]any)
		switch outbound["tag"] {
		case "steer-route-proxy":
			proxy = outbound
		case "steer-route-chained":
			chained = outbound
		}
	}
	if proxy == nil || chained == nil {
		t.Fatalf("route-private outbounds are missing: %#v", outbounds)
	}
	if proxy["type"] != "vless" || proxy["detour"] != nil {
		t.Fatalf("base route outbound is wrong: %#v", proxy)
	}
	if chained["type"] != "vless" || chained["detour"] != "steer-route-proxy" {
		t.Fatalf("chained route outbound lost detour: %#v", chained)
	}
	encoded, _ := json.Marshal(outbounds)
	if strings.Contains(string(encoded), "steer-node-node") || strings.Contains(string(encoded), `"type":"selector"`) {
		t.Fatalf("legacy global node selector leaked into route-private compilation: %s", encoded)
	}
	chain := CompileRouteChainOutbounds(intent, "chained")
	chainJSON, _ := json.Marshal(chain)
	if len(chain) != 2 || !strings.Contains(string(chainJSON), `"tag":"steer-route-proxy"`) || !strings.Contains(string(chainJSON), `"tag":"steer-route-chained"`) {
		t.Fatalf("route test did not retain the complete target chain: %s", chainJSON)
	}
	if strings.Contains(string(chainJSON), `"tag":"steer-route-direct"`) || strings.Contains(string(chainJSON), `"tag":"steer-route-block"`) {
		t.Fatalf("route test included unrelated outbounds: %s", chainJSON)
	}
}

func TestCompileMultiNodeRoutePoolSelectorAndURLTest(t *testing.T) {
	intent := representativeIntent()
	n1 := model.Node{ID: "node_a", Enabled: true, Type: "socks", Server: "a.example", ServerPort: 1080}
	n2 := model.Node{ID: "node_b", Enabled: true, Type: "socks", Server: "b.example", ServerPort: 1080}
	intent.Nodes = append(intent.Nodes, n1, n2)
	intent.Routes = append(intent.Routes, model.Route{
		ID: "pool", Enabled: true, Kind: "single", Nodes: []string{"node_a", "node_b"}, Detour: "proxy",
	})

	bundle := Compile(intent, testOptions())
	outbounds := compiledOutbounds(bundle.SingBox["outbounds"].([]any))
	wantMembers := []string{"steer-route-pool-node-node_a", "steer-route-pool-node-node_b"}

	for _, tag := range wantMembers {
		member := outbounds[tag]
		if member == nil || member["type"] != "socks" || member["detour"] != "steer-route-proxy" {
			t.Fatalf("multi-node member %s lost type or detour: %#v", tag, member)
		}
	}

	autoOutbound := outbounds["steer-route-pool-auto"]
	if autoOutbound == nil || autoOutbound["type"] != "urltest" {
		t.Fatalf("missing inner urltest outbound steer-route-pool-auto: %#v", outbounds)
	}
	if !reflect.DeepEqual(autoOutbound["outbounds"], wantMembers) ||
		autoOutbound["interval"] != "3m" ||
		autoOutbound["tolerance"] != 50 ||
		autoOutbound["url"] != intent.Main.ProbeProxyURL {
		t.Fatalf("unexpected urltest outbound fields: %#v", autoOutbound)
	}

	selector := outbounds["steer-route-pool"]
	if selector == nil || selector["type"] != "selector" {
		t.Fatalf("missing outer selector outbound steer-route-pool: %#v", outbounds)
	}
	wantSelectorOutbounds := append(append([]string{}, wantMembers...), "steer-route-pool-auto")
	if !reflect.DeepEqual(selector["outbounds"], wantSelectorOutbounds) ||
		selector["default"] != wantMembers[0] ||
		selector["interrupt_exist_connections"] != false {
		t.Fatalf("unexpected selector outbound fields: %#v", selector)
	}

	// Single-node proxy route remains a direct node outbound without selector/-auto.
	if outbounds["steer-route-proxy"]["type"] != "vless" {
		t.Fatalf("single-node route changed unexpectedly: %#v", outbounds["steer-route-proxy"])
	}
	if _, exists := outbounds["steer-route-proxy-auto"]; exists {
		t.Fatalf("single-node route unexpectedly emitted -auto outbound")
	}

	// CompileRouteChainOutbounds preserves the full selector + urltest + detour chain,
	// and omits urltest.url when ProbeProxyURL is empty.
	intent.Main.ProbeProxyURL = ""
	chain := compiledOutbounds(CompileRouteChainOutbounds(intent, "pool"))
	if chain["steer-route-pool"]["type"] != "selector" ||
		chain["steer-route-pool"]["default"] != wantMembers[0] ||
		chain["steer-route-pool-auto"]["type"] != "urltest" ||
		chain["steer-route-proxy"]["type"] != "vless" {
		t.Fatalf("route chain compilation drifted: %#v", chain)
	}
	if _, exists := chain["steer-route-pool-auto"]["url"]; exists {
		t.Fatalf("empty ProbeProxyURL should omit urltest url: %#v", chain["steer-route-pool-auto"])
	}
}

func TestCompileRouteUDPNodesPoolSelectorAndURLTest(t *testing.T) {
	intent := representativeIntent()
	n1 := model.Node{ID: "node_a", Enabled: true, Type: "socks", Server: "a.example", ServerPort: 1080}
	n2 := model.Node{ID: "node_b", Enabled: true, Type: "socks", Server: "b.example", ServerPort: 1080}
	intent.Nodes = append(intent.Nodes, n1, n2)
	intent.Routes = append(intent.Routes,
		model.Route{
			ID: "udp_pool", Enabled: true, Kind: "single",
			Nodes: []string{"node_a", "node_b"}, UDPNodes: []string{"node_a", "node_b"}, Detour: "proxy",
		},
		model.Route{
			ID: "udp_single", Enabled: true, Kind: "single",
			Nodes: []string{"node_a", "node_b"}, UDPNodes: []string{"node_b"},
		},
	)
	intent.Rules = append(intent.Rules[:len(intent.Rules)-1],
		model.Rule{ID: "udp_rule", Enabled: true, DNSProfile: "public", Route: "udp_pool", DomainMatch: []string{"domain:udp.example"}},
		model.Rule{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "udp_pool"},
	)

	bundle := Compile(intent, testOptions())
	outbounds := compiledOutbounds(bundle.SingBox["outbounds"].([]any))
	wantUDPMembers := []string{"steer-route-udp_pool-udp-node-node_a", "steer-route-udp_pool-udp-node-node_b"}

	for _, tag := range wantUDPMembers {
		member := outbounds[tag]
		if member == nil || member["type"] != "socks" || member["detour"] != "steer-route-proxy" {
			t.Fatalf("UDP pool member %s lost type or detour: %#v", tag, member)
		}
	}

	udpAuto := outbounds["steer-route-udp_pool-udp-auto"]
	if udpAuto == nil || udpAuto["type"] != "urltest" ||
		!reflect.DeepEqual(udpAuto["outbounds"], wantUDPMembers) ||
		udpAuto["interval"] != "3m" ||
		udpAuto["tolerance"] != 50 ||
		udpAuto["url"] != intent.Main.ProbeProxyURL {
		t.Fatalf("unexpected UDP pool urltest outbound: %#v", udpAuto)
	}

	udpSelector := outbounds["steer-route-udp_pool-udp"]
	wantUDPSelectorOutbounds := append(append([]string{}, wantUDPMembers...), "steer-route-udp_pool-udp-auto")
	if udpSelector == nil || udpSelector["type"] != "selector" ||
		!reflect.DeepEqual(udpSelector["outbounds"], wantUDPSelectorOutbounds) ||
		udpSelector["default"] != wantUDPMembers[0] ||
		udpSelector["interrupt_exist_connections"] != false {
		t.Fatalf("unexpected UDP pool selector outbound: %#v", udpSelector)
	}

	// Single-element udp_nodes compiles directly to -udp without selector/-udp-auto.
	if outbounds["steer-route-udp_single-udp"]["type"] != "socks" {
		t.Fatalf("single-element udp_nodes did not compile directly: %#v", outbounds["steer-route-udp_single-udp"])
	}
	if _, exists := outbounds["steer-route-udp_single-udp-auto"]; exists {
		t.Fatalf("single-element udp_nodes unexpectedly emitted -udp-auto")
	}

	// Route rules target steer-route-udp_pool-udp for UDP traffic (both explicit rule and default rule).
	routeRules := string(mustJSON(bundle.SingBox["route"].(map[string]any)["rules"]))
	if !strings.Contains(routeRules, `"outbound":"steer-route-udp_pool-udp"`) {
		t.Fatalf("route rules did not target steer-route-udp_pool-udp: %s", routeRules)
	}
}

// domainStrategyIntent has the global bootstrap strategy prefer_ipv6, a
// domain node pinned to IPv4 (osa), a domain node that follows bootstrap (lax)
// and an IP node whose strategy has nothing to resolve.
func domainStrategyIntent() model.Intent {
	intent := representativeIntent()
	intent.Bootstrap.Strategy = "prefer_ipv6"
	intent.Nodes = []model.Node{
		{ID: "osa", Enabled: true, Type: "socks", Server: "osa.example", ServerPort: 1080, DomainStrategy: "prefer_ipv4"},
		{ID: "lax", Enabled: true, Type: "socks", Server: "lax.example", ServerPort: 1080},
		{ID: "literal", Enabled: true, Type: "socks", Server: "2001:db8::10", ServerPort: 1080, DomainStrategy: "ipv4_only"},
	}
	intent.Routes = []model.Route{
		{ID: "direct", Enabled: true, Kind: "direct"},
		{ID: "proxy", Enabled: true, Kind: "single", Node: "osa"},
		{ID: "lax_route", Enabled: true, Kind: "single", Node: "lax"},
		{ID: "literal_route", Enabled: true, Kind: "single", Node: "literal"},
		{ID: "osa_via_lax", Enabled: true, Kind: "single", Node: "osa", Detour: "lax_route"},
		{ID: "lax_via_osa", Enabled: true, Kind: "single", Node: "lax", Detour: "proxy"},
		{ID: "block", Enabled: true, Kind: "block"},
	}
	return intent
}

func compiledOutbounds(outbounds []any) map[string]map[string]any {
	result := map[string]map[string]any{}
	for _, raw := range outbounds {
		outbound := raw.(map[string]any)
		result[outbound["tag"].(string)] = outbound
	}
	return result
}

func TestCompileNodeDomainStrategyPinsOnlyDomainServers(t *testing.T) {
	bundle := Compile(domainStrategyIntent(), testOptions())
	outbounds := compiledOutbounds(bundle.SingBox["outbounds"].([]any))
	want := map[string]any{"server": BootstrapDNSServerTag, "strategy": "prefer_ipv4"}
	for _, tag := range []string{"steer-route-proxy", "steer-route-osa_via_lax"} {
		if got := outbounds[tag]["domain_resolver"]; !reflect.DeepEqual(got, want) {
			t.Fatalf("%s domain resolver = %#v, want %#v", tag, got, want)
		}
	}
	for _, tag := range []string{"steer-route-lax_route", "steer-route-literal_route", "steer-route-lax_via_osa"} {
		if resolver, exists := outbounds[tag]["domain_resolver"]; exists {
			t.Fatalf("%s must follow route.default_domain_resolver, got %#v", tag, resolver)
		}
	}
	if outbounds["steer-route-osa_via_lax"]["detour"] != "steer-route-lax_route" || outbounds["steer-route-lax_via_osa"]["detour"] != "steer-route-proxy" {
		t.Fatalf("domain strategy changed the detour chain: %#v", outbounds)
	}
	defaultResolver := bundle.SingBox["route"].(map[string]any)["default_domain_resolver"].(map[string]any)
	if defaultResolver["server"] != BootstrapDNSServerTag || defaultResolver["strategy"] != "prefer_ipv6" {
		t.Fatalf("node strategy leaked into the global domain resolver: %#v", defaultResolver)
	}
	assertDomainResolversAreDefined(t, bundle.SingBox)
}

func TestCompileNodeDomainStrategyDoesNotChangeOtherOutputs(t *testing.T) {
	base := domainStrategyIntent()
	base.Nodes[0].DomainStrategy = ""
	base.Nodes[2].DomainStrategy = ""
	unset := Compile(base, testOptions())
	if strings.Contains(string(mustJSON(unset.SingBox["outbounds"])), "domain_resolver") {
		t.Fatalf("nodes without a domain strategy gained a domain resolver: %s", mustJSON(unset.SingBox["outbounds"]))
	}

	// A strategy on an IP literal server has nothing to resolve.
	literal := base
	literal.Nodes = append([]model.Node(nil), base.Nodes...)
	literal.Nodes[2].DomainStrategy = "ipv4_only"
	compiled := Compile(literal, testOptions())
	if !reflect.DeepEqual(compiled.SingBox, unset.SingBox) || compiled.RuntimeDigest != unset.RuntimeDigest {
		t.Fatal("a domain strategy on an IP literal server changed the runtime configuration")
	}

	pinned := base
	pinned.Nodes = append([]model.Node(nil), base.Nodes...)
	pinned.Nodes[0].DomainStrategy = "prefer_ipv4"
	if Compile(pinned, testOptions()).RuntimeDigest == unset.RuntimeDigest {
		t.Fatal("a domain strategy on a domain server must change the runtime configuration")
	}
}

func TestCompileRouteChainAndProbeOutboundsKeepNodeDomainStrategy(t *testing.T) {
	intent := domainStrategyIntent()
	want := map[string]any{"server": BootstrapDNSServerTag, "strategy": "prefer_ipv4"}
	chain := compiledOutbounds(CompileRouteChainOutbounds(intent, "lax_via_osa"))
	if len(chain) != 2 || !reflect.DeepEqual(chain["steer-route-proxy"]["domain_resolver"], want) {
		t.Fatalf("route chain lost the detour node's domain strategy: %#v", chain)
	}
	if _, exists := chain["steer-route-lax_via_osa"]["domain_resolver"]; exists {
		t.Fatalf("route chain pinned a node that follows bootstrap: %#v", chain)
	}
	chain = compiledOutbounds(CompileRouteChainOutbounds(intent, "osa_via_lax"))
	if !reflect.DeepEqual(chain["steer-route-osa_via_lax"]["domain_resolver"], want) || chain["steer-route-osa_via_lax"]["detour"] != "steer-route-lax_route" {
		t.Fatalf("route chain lost the exit node's domain strategy: %#v", chain)
	}
	node := CompileNodeOutbound(intent.Nodes[0])
	if node["tag"] != "steer-node-osa" || !reflect.DeepEqual(node["domain_resolver"], want) {
		t.Fatalf("node probe outbound lost its domain strategy: %#v", node)
	}
	for _, other := range intent.Nodes[1:] {
		if resolver, exists := CompileNodeOutbound(other)["domain_resolver"]; exists {
			t.Fatalf("node probe outbound %s gained a domain resolver: %#v", other.ID, resolver)
		}
	}
}

// assertDomainResolversAreDefined checks that every domain_resolver in a
// sing-box configuration names one of its DNS servers.
func assertDomainResolversAreDefined(t *testing.T, config map[string]any) {
	t.Helper()
	servers := map[string]bool{}
	for _, raw := range config["dns"].(map[string]any)["servers"].([]any) {
		servers[raw.(map[string]any)["tag"].(string)] = true
	}
	for _, raw := range config["outbounds"].([]any) {
		outbound := raw.(map[string]any)
		if resolver, exists := outbound["domain_resolver"]; exists && !servers[resolver.(map[string]any)["server"].(string)] {
			t.Fatalf("%s resolves through an undefined DNS server: %#v", outbound["tag"], resolver)
		}
	}
}

func TestCompileSingBoxProxyNodeFamilies(t *testing.T) {
	base := representativeIntent()
	base.Nodes = []model.Node{
		{ID: "ss", Enabled: true, Type: "shadowsocks", Server: "ss.example", ServerPort: 8388, NodeCredentials: model.NodeCredentials{Password: "secret"}, NodeProtocol: model.NodeProtocol{Method: "2022-blake3-aes-128-gcm"}},
		{ID: "vmess", Enabled: true, Type: "vmess", Server: "vmess.example", ServerPort: 443, NodeCredentials: model.NodeCredentials{UUID: "00000000-0000-4000-8000-000000000001"}, NodeProtocol: model.NodeProtocol{Security: "auto"}, NodeTransport: model.NodeTransport{Transport: "ws", TransportPath: "/ws"}, NodeTLS: model.NodeTLS{TLSServerName: "vmess.example"}},
		{ID: "tuic", Enabled: true, Type: "tuic", Server: "tuic.example", ServerPort: 443, NodeCredentials: model.NodeCredentials{UUID: "00000000-0000-4000-8000-000000000002", Password: "secret"}, NodeTLS: model.NodeTLS{TLSServerName: "tuic.example"}},
		{ID: "ssh", Enabled: true, Type: "ssh", Server: "ssh.example", ServerPort: 22, NodeCredentials: model.NodeCredentials{Username: "root", Password: "secret"}},
	}
	base.Routes[1].Node = "ss"
	base.Routes = append(base.Routes,
		model.Route{ID: "vmess_route", Enabled: true, Kind: "single", Node: "vmess"},
		model.Route{ID: "tuic_route", Enabled: true, Kind: "single", Node: "tuic"},
		model.Route{ID: "ssh_route", Enabled: true, Kind: "single", Node: "ssh"},
	)
	bundle := Compile(base, testOptions())
	encoded, _ := json.Marshal(bundle.SingBox["outbounds"])
	for _, expected := range []string{`"type":"shadowsocks"`, `"type":"vmess"`, `"type":"tuic"`, `"type":"ssh"`} {
		if !strings.Contains(string(encoded), expected) {
			t.Fatalf("compiled outbounds missing %s: %s", expected, encoded)
		}
	}
}

func TestCompileHTTPFingerprintAlwaysEnablesTLS(t *testing.T) {
	tests := []struct {
		name        string
		credentials model.NodeCredentials
		fingerprint string
		wantTLS     bool
	}{
		{name: "fingerprint only", fingerprint: "chrome", wantTLS: true},
		{name: "fingerprint with authentication", credentials: model.NodeCredentials{Username: "user", Password: "secret"}, fingerprint: "chrome", wantTLS: true},
		{name: "plain HTTP", credentials: model.NodeCredentials{Username: "user", Password: "secret"}},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			node := model.Node{
				ID: "http", Enabled: true, Type: "http", Server: "proxy.example", ServerPort: 8080,
				NodeCredentials: test.credentials,
				NodeTLS:         model.NodeTLS{UTLSFingerprint: test.fingerprint},
			}
			if validation := model.ValidateNode(node); !validation.OK {
				t.Fatalf("HTTP node was rejected: %#v", validation.Errors)
			}
			outbound := CompileNodeOutbound(node)
			tls, hasTLS := outbound["tls"].(map[string]any)
			if hasTLS != test.wantTLS {
				t.Fatalf("unexpected TLS projection: %#v", outbound)
			}
			if test.wantTLS {
				if tls["enabled"] != true {
					t.Fatalf("TLS was not enabled: %#v", tls)
				}
				utls, ok := tls["utls"].(map[string]any)
				if !ok || utls["enabled"] != true || utls["fingerprint"] != test.fingerprint {
					t.Fatalf("uTLS fingerprint was not projected: %#v", tls)
				}
			}
			capabilities := requiredCapabilities(model.Intent{Nodes: []model.Node{node}}, Target{})
			if hasString(capabilities, "with_utls") != (test.fingerprint != "") {
				t.Fatalf("uTLS capability does not match TLS projection: %#v", capabilities)
			}
		})
	}
}

func TestCompileVLESSRealityDoesNotSilentlyDowngrade(t *testing.T) {
	tests := []struct {
		name        string
		tls         model.NodeTLS
		wantReality bool
	}{
		{name: "ordinary TLS", tls: model.NodeTLS{TLSServerName: "proxy.example"}},
		{name: "complete Reality", tls: model.NodeTLS{TLSServerName: "proxy.example", RealityPublicKey: "public-key", RealityShortID: "0123456789abcdef"}, wantReality: true},
		{name: "partial Reality stays explicit", tls: model.NodeTLS{TLSServerName: "proxy.example", RealityShortID: "0123456789abcdef"}, wantReality: true},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			node := model.Node{
				ID: "vless", Enabled: true, Type: "vless", Server: "proxy.example", ServerPort: 443,
				NodeCredentials: model.NodeCredentials{UUID: "00000000-0000-4000-8000-000000000001"},
				NodeTLS:         test.tls,
			}
			outbound := CompileNodeOutbound(node)
			tls, ok := outbound["tls"].(map[string]any)
			if !ok || tls["enabled"] != true {
				t.Fatalf("VLESS TLS was not generated: %#v", outbound)
			}
			reality, hasReality := tls["reality"].(map[string]any)
			if hasReality != test.wantReality {
				t.Fatalf("unexpected Reality projection: %#v", tls)
			}
			if test.wantReality && reality["enabled"] != true {
				t.Fatalf("Reality was not enabled: %#v", reality)
			}
			if test.name == "complete Reality" && (reality["public_key"] != test.tls.RealityPublicKey || reality["short_id"] != test.tls.RealityShortID) {
				t.Fatalf("complete Reality fields were not projected: %#v", reality)
			}
		})
	}
}

func TestCompileTUICALPN(t *testing.T) {
	node := model.Node{
		ID: "tuic", Enabled: true, Type: "tuic", Server: "example.com", ServerPort: 39823,
		NodeCredentials: model.NodeCredentials{UUID: "00000000-0000-4000-8000-000000000001"},
		NodeTLS:         model.NodeTLS{TLSServerName: "example.com", ALPN: []string{"h3", "h2"}},
	}
	outbound := CompileNodeOutbound(node)
	tls, ok := outbound["tls"].(map[string]any)
	if !ok {
		t.Fatalf("TUIC TLS was not generated: %#v", outbound)
	}
	if !reflect.DeepEqual(tls["alpn"], []string{"h3", "h2"}) {
		t.Fatalf("TUIC ALPN was not projected to sing-box TLS: %#v", tls)
	}
	if _, exists := outbound["password"]; exists {
		t.Fatalf("empty TUIC password must not be fabricated: %#v", outbound)
	}
}

func TestCompileDefaultVLESSTransportsAreEquivalent(t *testing.T) {
	node := model.Node{
		ID: "vless", Enabled: true, Type: "vless", Server: "proxy.example", ServerPort: 443,
		NodeCredentials: model.NodeCredentials{UUID: "00000000-0000-4000-8000-000000000001"},
		NodeTransport:   model.NodeTransport{Flow: "xtls-rprx-vision"},
		NodeTLS: model.NodeTLS{
			TLSServerName: "proxy.example", RealityPublicKey: "public-key",
			RealityShortID: "0123456789abcdef", UTLSFingerprint: "chrome",
		},
	}
	var expected map[string]any
	for _, transport := range []string{"", "tcp", "raw"} {
		node.Transport = transport
		outbound := CompileNodeOutbound(node)
		if _, exists := outbound["transport"]; exists {
			t.Fatalf("%q must compile without a V2Ray transport object: %#v", transport, outbound)
		}
		if expected == nil {
			expected = outbound
		} else if !reflect.DeepEqual(outbound, expected) {
			t.Fatalf("%q transport changed outbound semantics: got %#v, want %#v", transport, outbound, expected)
		}
	}
}

func TestCompileEnablesCacheFileForSelectorWithoutGeoOrDNSPersist(t *testing.T) {
	intent := representativeIntent()
	intent.Main.DNSCachePersist = false
	intent.Nodes = append(intent.Nodes, model.Node{
		ID: "node2", Enabled: true, Type: "socks", Server: "192.0.2.20", ServerPort: 1080,
	})
	intent.Routes[1] = model.Route{ID: "proxy", Enabled: true, Kind: "single", Nodes: []string{"node", "node2"}}
	intent.Rules = []model.Rule{
		{ID: "service", Enabled: true, DNSProfile: "public", Route: "proxy", DomainMatch: []string{"domain:example.com"}},
		{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "direct"},
	}

	bundle := Compile(intent, testOptions())
	experimental, ok := bundle.SingBox["experimental"].(map[string]any)
	if !ok {
		t.Fatalf("expected experimental block, got %#v", bundle.SingBox)
	}
	cache, ok := experimental["cache_file"].(map[string]any)
	if !ok {
		t.Fatalf("expected cache_file to persist selector choice even without geo/dns persist: %#v", experimental)
	}
	if cache["enabled"] != true || cache["path"] != "/var/lib/steer/cache.db" || cache["cache_id"] != "steer" {
		t.Fatalf("unexpected cache_file: %#v", cache)
	}
	if _, hasDNS := cache["store_dns"]; hasDNS {
		t.Fatalf("store_dns should remain omitted when DNSCachePersist is false: %#v", cache)
	}
}

func hasString(values []string, expected string) bool {
	for _, value := range values {
		if value == expected {
			return true
		}
	}
	return false
}

func icmpBypassRule(rules []any) map[string]any {
	index := icmpIndex(rules)
	if index < 0 {
		return nil
	}
	return rules[index].(map[string]any)
}

func icmpIndex(rules []any) int {
	for index, raw := range rules {
		rule := raw.(map[string]any)
		if reflect.DeepEqual(rule["network"], []string{"icmp"}) {
			return index
		}
	}
	return -1
}

func sniffIndex(rules []any) int {
	for index, raw := range rules {
		if raw.(map[string]any)["action"] == "sniff" {
			return index
		}
	}
	return -1
}
