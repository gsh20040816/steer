// SPDX-License-Identifier: GPL-3.0-or-later

package nftables

import (
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestRenderStaticBypassRuleset(t *testing.T) {
	out := Render(Config{
		TunInterface:     "steer0",
		InputMark:        0x2023,
		OutputMark:       0x2024,
		DNSPort:          1053,
		IncludeNTPBypass: true,
		UnderlayIPv4:     []string{"223.5.5.5"},
		UnderlayIPv6:     []string{"2400:3200::1"},
		Bypass: model.Bypass{
			GeoIPCN:          true,
			Interfaces:       []string{"docker0"},
			SourceCIDRs:      []string{"172.18.0.0/16"},
			DestCIDRs:        []string{"202.120.0.0/16", "2001:da8:8000::/48"},
			IPv6Suffixes:     []string{"::42:acff:fe11:10"},
			Ports:            []int{51413, 6881},
			ProxyOverrideIPs: []string{"1.1.1.1"},
		},
		GeoIPCNFile: "/usr/share/steer/geodata-seed/rules/steer-geoip-cn.nft",
	})

	required := []string{
		"type filter hook prerouting priority mangle - 2;",
		"type route hook output priority mangle - 3;",
		"meta l4proto { icmp, icmpv6 } meta mark set 0x2024 return",
		"meta l4proto { tcp, udp } th dport 53 return",
		`iifname { "docker0" } counter meta mark set 0x2024 return`,
		"ip daddr @proxy_override_v4 return",
		"ip daddr @underlay_v4 counter meta mark set 0x2024 return",
		"ip6 daddr @underlay_v6 counter meta mark set 0x2024 return",
		"ip daddr @geoip_cn_v4 counter meta mark set 0x2024 return",
		"ip6 daddr @geoip_cn_v6 counter meta mark set 0x2024 return",
		"meta l4proto { tcp, udp } th dport { 6881, 51413 } counter meta mark set 0x2024 return",
		"ip6 saddr & ::ffff:ffff:ffff:ffff == ::42:acff:fe11:10 counter meta mark set 0x2024 return",
		"meta l4proto udp udp dport 123 counter meta mark set 0x2024 return",
		`include "/usr/share/steer/geodata-seed/rules/steer-geoip-cn.nft"`,
	}
	for _, needle := range required {
		if !strings.Contains(out, needle) {
			t.Fatalf("missing expected nftables rule %q in:\n%s", needle, out)
		}
	}
	// Underlay safety invariant MUST precede proxy_override, which MUST precede geoip_cn.
	underlayIdx := strings.Index(out, "ip daddr @underlay_v4 counter meta mark set 0x2024 return")
	overrideIdx := strings.Index(out, "ip daddr @proxy_override_v4 return")
	geoIdx := strings.Index(out, "ip daddr @geoip_cn_v4 counter meta mark set 0x2024 return")
	if underlayIdx < 0 || overrideIdx < 0 || geoIdx < 0 || underlayIdx >= overrideIdx || overrideIdx >= geoIdx {
		t.Fatalf("expected underlay < proxy_override < geoip_cn ordering")
	}
	if strings.Contains(out, "ether saddr") {
		t.Fatalf("legacy MAC bypass must not be emitted")
	}
	outputChain := out[strings.Index(out, "chain bypass_output"):strings.Index(out, "chain dns_prerouting")]
	if !strings.Contains(outputChain, `oifname "steer0" return`) {
		t.Fatalf("bypass_output must keep oifname steer0 return so source-specific IPv6 sockets are not rerouted into ENETUNREACH:\n%s", outputChain)
	}
	if strings.Contains(outputChain, "ct mark set") {
		t.Fatalf("bypass_output must not emit steer0 inbound ct mark rule:\n%s", outputChain)
	}
	preroutingChain := out[strings.Index(out, "chain bypass_prerouting"):strings.Index(out, "chain bypass_output")]
	ctMarkRule := `iifname "steer0" meta l4proto udp ct mark 0 ct mark set 0x2023 return`
	iifReturn := `iifname "steer0" return`
	ctIdx := strings.Index(preroutingChain, ctMarkRule)
	iifIdx := strings.Index(preroutingChain, iifReturn)
	if ctIdx < 0 || iifIdx < 0 || ctIdx >= iifIdx {
		t.Fatalf("bypass_prerouting must mark inbound steer0 UDP conntrack entries before iifname steer0 return:\n%s", preroutingChain)
	}
}

func TestCollectAndRenderLeadingDirectRulesAndBypassPortRanges(t *testing.T) {
	intent := model.Intent{
		Main: model.Main{
			Bypass: model.Bypass{
				GeoIPCN:    true,
				Ports:      []int{51413},
				PortRanges: []string{"32000:33000"},
			},
		},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single"},
		},
		Rules: []model.Rule{
			{ID: "priv_dns", Enabled: true, Route: "direct", DomainMatch: []string{"domain:lan"}},
			{ID: "remote_rs_direct", Enabled: true, Route: "direct", RuleSet: []string{"rs_direct"}, Network: []string{"tcp"}, Port: []int{443}},
			{ID: "mac_only", Enabled: true, Route: "direct", SourceMACAddress: []string{"02:00:00:00:00:10"}},
			{ID: "ssh_direct", Enabled: true, Route: "direct", IPMatch: []string{"69.63.205.9/32", "2605:52c0:1::1/128"}, Network: []string{"tcp"}, Port: []int{22, 26765}},
			{ID: "fh4", Enabled: true, Route: "direct", SourceMACAddress: []string{"34:5A:60:C7:66:B8"}, Network: []string{"udp"}, Port: []int{3075}, PortRange: []string{"30000:31000"}},
			{ID: "proxy_rule", Enabled: true, Route: "proxy", DomainMatch: []string{"domain:example.com"}},
			{ID: "after_proxy", Enabled: true, Route: "direct", Network: []string{"udp"}, PortRange: []string{"40000:41000"}},
		},
	}

	directRules := CollectDirectRules(intent)
	if len(directRules) != 2 || directRules[0].ID != "ssh_direct" || directRules[1].ID != "fh4" {
		t.Fatalf("unexpected collected direct rules: %#v", directRules)
	}

	out := Render(Config{
		TunInterface: "steer0",
		InputMark:    0x2023,
		OutputMark:   0x2024,
		DNSPort:      1053,
		Bypass:       intent.Main.Bypass,
		DirectRules:  directRules,
	})
	preroutingChain := out[strings.Index(out, "chain bypass_prerouting"):strings.Index(out, "chain bypass_output")]
	outputChain := out[strings.Index(out, "chain bypass_output"):strings.Index(out, "chain dns_prerouting")]

	for _, expected := range []string{
		"meta l4proto { tcp, udp } th dport { 32000-33000, 51413 } counter meta mark set 0x2024 return",
		"ip daddr { 69.63.205.9/32 } meta l4proto tcp th dport { 22, 26765 } counter meta mark set 0x2024 return",
		"ip6 daddr { 2605:52c0:1::1/128 } meta l4proto tcp th dport { 22, 26765 } counter meta mark set 0x2024 return",
		"ether saddr { 34:5a:60:c7:66:b8 } meta l4proto udp th dport { 3075, 30000-31000 } counter meta mark set 0x2024 return",
	} {
		if !strings.Contains(preroutingChain, expected) {
			t.Fatalf("missing prerouting direct rule %q in:\n%s", expected, preroutingChain)
		}
	}
	if strings.Contains(preroutingChain, "02:00:00:00:00:10") {
		t.Fatalf("pure MAC rule must stay out of nftables bypass_prerouting:\n%s", preroutingChain)
	}
	if strings.Contains(preroutingChain, "40000-41000") {
		t.Fatalf("direct rule after proxy rule must not sink to nftables:\n%s", preroutingChain)
	}
	if !strings.Contains(outputChain, "ip daddr { 69.63.205.9/32 } meta l4proto tcp th dport { 22, 26765 }") {
		t.Fatalf("expected non-source direct rule in bypass_output:\n%s", outputChain)
	}
	if strings.Contains(outputChain, "ether saddr") {
		t.Fatalf("bypass_output must not emit ether saddr:\n%s", outputChain)
	}
	overrideIdx := strings.Index(preroutingChain, "ip daddr @proxy_override_v4 return")
	fh4Idx := strings.Index(preroutingChain, "34:5a:60:c7:66:b8")
	geoIdx := strings.Index(preroutingChain, "ip daddr @geoip_cn_v4 counter meta mark set 0x2024 return")
	if overrideIdx >= fh4Idx || fh4Idx >= geoIdx {
		t.Fatalf("expected proxy_override < sunk direct rules < geoip_cn ordering:\n%s", preroutingChain)
	}
}
