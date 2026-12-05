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
