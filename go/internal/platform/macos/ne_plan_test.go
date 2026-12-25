// SPDX-License-Identifier: GPL-3.0-or-later

package macos

import (
	"encoding/json"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
)

func TestNEPlanProjectsNetworkSettingsAndCarvesOutWireGuardFromPrivateExclusions(t *testing.T) {
	value := validIntent()
	// Without WireGuard, RFC1918/CGNAT/ULA ranges are excluded in kernel while
	// system-owned wildcard/loopback/link-local/multicast ranges are omitted
	// from both included and excluded routes.
	baseSettings, err := NewPlan(value).NetworkSettings()
	if err != nil {
		t.Fatalf("base NetworkSettings() failed: %v", err)
	}
	// Wildcard, loopback, link-local, multicast, and broadcast/reserved ranges
	// must be in NEITHER includedRoutes NOR excludedRoutes so unconstrained path
	// lookups stay on the physical WAN interface (en0) and per-interface
	// link-local/multicast sockets (awdl0/nan0 for iPhone Mirroring, AirDrop,
	// Continuity, mDNS, NDP) are neither hijacked into utun nor pinned to en0
	// under enforceRoutes = true.
	untouchedAddrs := []string{
		"0.0.0.0", "0.1.2.3",
		"127.0.0.1",
		"169.254.0.1", "169.254.255.254",
		"224.0.0.251", "239.255.255.250",
		"240.0.0.1", "255.255.255.255",
		"::", "::1", "::ffff:192.0.2.1",
		"fe80::1", "fe80::44f3:64ff:fe60:58fb", "febf::1",
		"ff02::1", "ff02::fb", "ff02::1:ff60:58fb",
	}
	for _, addr := range untouchedAddrs {
		if neIncludedContains(baseSettings, addr) {
			t.Fatalf("NE included routes must not cover system-owned address %s", addr)
		}
		if neExcludedContains(baseSettings, addr) {
			t.Fatalf("NE excluded routes must not cover system-owned address %s (pins non-en0 interfaces like awdl0 to en0 under enforceRoutes)", addr)
		}
	}
	for _, mustInclude := range []string{
		"1.1.1.1", "8.8.8.8", "126.255.255.254", "128.0.0.1",
		"169.253.255.255", "169.255.0.1", "172.64.155.209",
		"198.18.0.1", "198.18.0.2", "223.255.255.254",
		"2001:4860:4860::8888", "2606:4700:4700::1111",
		"fdfe:dcba:9876::1", "fdfe:dcba:9876::2",
		"fe7f::1", "fec0::1",
	} {
		if !neIncludedContains(baseSettings, mustInclude) {
			t.Fatalf("NE included routes must cover %s", mustInclude)
		}
	}
	if slices.Contains(baseSettings.DNSServers, baseSettings.TunnelRemoteAddress) {
		t.Fatalf("TunnelRemoteAddress %s must not collide with DNSServers %v", baseSettings.TunnelRemoteAddress, baseSettings.DNSServers)
	}
	for _, expected := range []NERouteIPv4{
		{DestinationAddress: "10.0.0.0", SubnetMask: "255.0.0.0"},
		{DestinationAddress: "172.16.0.0", SubnetMask: "255.240.0.0"},
		{DestinationAddress: "192.168.0.0", SubnetMask: "255.255.0.0"},
		{DestinationAddress: "100.64.0.0", SubnetMask: "255.192.0.0"},
	} {
		if !slices.Contains(baseSettings.IPv4ExcludedRoutes, expected) {
			t.Fatalf("expected %v in excluded routes for LAN/CaptivePortal safety, got %v", expected, baseSettings.IPv4ExcludedRoutes)
		}
	}
	// ULA fc00::/7 must remain excluded for LAN safety while carving out the
	// TUN's own IPv6 subnet (fdfe:dcba:9876::/126) so IPv6 DNS reaches utun.
	for _, addr := range []string{"fc00::1", "fd12:3456::1", "fdfe:dcba:9876::4"} {
		if !neExcludedContains(baseSettings, addr) {
			t.Fatalf("expected ULA address %s to remain excluded in NE settings", addr)
		}
	}
	for _, mustNotExclude := range []string{
		"198.18.0.1", "198.18.0.2",
		"fdfe:dcba:9876::1", "fdfe:dcba:9876::2",
	} {
		if neExcludedContains(baseSettings, mustNotExclude) {
			t.Fatalf("NE excluded routes must not cover %s", mustNotExclude)
		}
	}

	// With WireGuard claiming 10.20.0.0/16 and fd20::/64, 10.0.0.0/8 is split so 10.20.0.0/16 enters TUN.
	value.WireGuardTunnels = []model.WireGuardTunnel{{
		ID:      "corp",
		Enabled: true,
		Address: []string{"10.20.0.2/32"},
		Peers: []model.WireGuardPeer{{
			PublicKey:  "peer-key",
			AllowedIPs: []string{"10.20.0.0/16", "fd20::/64"},
		}},
	}}

	plan := NewPlan(value)
	target := plan.NECompilerTarget()
	tunInbound := target.Inbounds[0].(map[string]any)
	if tunInbound["auto_route"] != false || tunInbound["mtu"] != NETunMTU {
		t.Fatalf("unexpected TUN inbound: %v", tunInbound)
	}

	settings, err := plan.NetworkSettings()
	if err != nil {
		t.Fatalf("NetworkSettings() with WireGuard failed: %v", err)
	}
	if slices.Contains(settings.IPv4ExcludedRoutes, NERouteIPv4{DestinationAddress: "10.0.0.0", SubnetMask: "255.0.0.0"}) {
		t.Fatalf("10.0.0.0/8 should have been split to carve out 10.20.0.0/16")
	}
	if slices.Contains(settings.IPv4ExcludedRoutes, NERouteIPv4{DestinationAddress: "10.20.0.0", SubnetMask: "255.255.0.0"}) {
		t.Fatalf("10.20.0.0/16 must not remain in excluded routes")
	}
	if !slices.Contains(settings.IPv4IncludedRoutes, NERouteIPv4{DestinationAddress: "10.20.0.0", SubnetMask: "255.255.0.0"}) {
		t.Fatalf("10.20.0.0/16 missing from included routes")
	}
	if !slices.Contains(settings.IPv6IncludedRoutes, NERouteIPv6{DestinationAddress: "fd20::", NetworkPrefixLength: 64}) {
		t.Fatalf("fd20::/64 missing from IPv6 included routes")
	}

	compiled := compiler.Compile(value, plan.NECompilerOptions("/tmp/steer-state"))
	InjectNECaptiveAndLocalRules(compiled.SingBox, compiler.RouteOutboundTag("direct"))
	dnsMap := compiled.SingBox["dns"].(map[string]any)
	dnsRules := dnsMap["rules"].([]any)
	firstDNS := dnsRules[0].(map[string]any)
	if firstDNS["server"] != LocalDHCPDNSServerTag {
		t.Fatalf("expected captive portal DNS rule first, got %v", firstDNS)
	}

	// Full-tunnel WireGuard (0.0.0.0/0 and ::/0) removes private/ULA exclusions so
	// private destinations behind the peer enter sing-box, while keeping link-local,
	// loopback, and multicast out of both includedRoutes and excludedRoutes for
	// iPhone Mirroring/AWDL/AirDrop/Bonjour safety.
	fullWG := validIntent()
	fullWG.WireGuardTunnels = []model.WireGuardTunnel{{
		ID:      "full",
		Enabled: true,
		Address: []string{"10.99.0.2/32"},
		Peers: []model.WireGuardPeer{{
			PublicKey:  "peer-key",
			AllowedIPs: []string{"0.0.0.0/0", "::/0"},
		}},
	}}
	fullSettings, err := NewPlan(fullWG).NetworkSettings()
	if err != nil {
		t.Fatalf("full-tunnel WireGuard NetworkSettings() failed: %v", err)
	}
	for _, unexpected := range []NERouteIPv4{
		{DestinationAddress: "10.0.0.0", SubnetMask: "255.0.0.0"},
		{DestinationAddress: "172.16.0.0", SubnetMask: "255.240.0.0"},
		{DestinationAddress: "192.168.0.0", SubnetMask: "255.255.0.0"},
		{DestinationAddress: "100.64.0.0", SubnetMask: "255.192.0.0"},
	} {
		if slices.Contains(fullSettings.IPv4ExcludedRoutes, unexpected) {
			t.Fatalf("full-tunnel WireGuard left private exclusion %v in place", unexpected)
		}
	}
	for _, ula := range []string{"fc00::1", "fd12:3456::1"} {
		if neExcludedContains(fullSettings, ula) {
			t.Fatalf("full-tunnel WireGuard left ULA address %s excluded", ula)
		}
		if !neIncludedContains(fullSettings, ula) {
			t.Fatalf("full-tunnel WireGuard must include ULA address %s", ula)
		}
	}
	for _, addr := range untouchedAddrs {
		if neIncludedContains(fullSettings, addr) || neExcludedContains(fullSettings, addr) {
			t.Fatalf("full-tunnel WireGuard must leave %s out of both included and excluded routes", addr)
		}
	}

	// Even an explicit WireGuard AllowedIPs entry overlapping link-local or
	// multicast must never leak into NE includedRoutes or excludedRoutes.
	overlapWG := validIntent()
	overlapWG.WireGuardTunnels = []model.WireGuardTunnel{{
		ID:      "overlap",
		Enabled: true,
		Address: []string{"10.99.0.2/32"},
		Peers: []model.WireGuardPeer{{
			PublicKey:  "peer-key",
			AllowedIPs: []string{"169.254.0.0/15", "fe80::/64", "ff02::/16"},
		}},
	}}
	overlapSettings, err := NewPlan(overlapWG).NetworkSettings()
	if err != nil {
		t.Fatalf("overlap WireGuard NetworkSettings() failed: %v", err)
	}
	for _, addr := range untouchedAddrs {
		if neIncludedContains(overlapSettings, addr) || neExcludedContains(overlapSettings, addr) {
			t.Fatalf("overlapping WireGuard AllowedIPs must not place %s into NE routes", addr)
		}
	}
	if !neIncludedContains(overlapSettings, "169.255.0.1") {
		t.Fatalf("non-link-local half of 169.254.0.0/15 must remain included")
	}
}

func TestPrivateRuleCaptureAndOrdering(t *testing.T) {
	v := validIntent()
	v.Routes = append(v.Routes, model.Route{ID: "deny", Kind: "block", Enabled: true}, model.Route{ID: "off", Kind: "single"})
	v.Rules = append([]model.Rule{
		{ID: "deny", Enabled: true, Route: "deny", DNSProfile: "dns", IPMatch: []string{"192.168.2.3", "10.1.0.0/16", "100.80.0.0/16", "fd10::/64", "127.0.0.1", "169.254.1.1", "ff02::1", "geoip:private", "203.0.113.0/24"}},
		{ID: "skip", Route: "deny", IPMatch: []string{"10.2.0.0/16"}},
		{ID: "local", Enabled: true, Route: "deny", Inbound: []string{"local"}, IPMatch: []string{"10.3.0.0/16"}},
		{ID: "direct", Enabled: true, Route: "direct", IPMatch: []string{"10.4.0.0/16"}},
		{ID: "off", Enabled: true, Route: "off", IPMatch: []string{"10.5.0.0/16"}},
	}, v.Rules...)
	p := NewPlan(v)
	x, err := p.computeExcludedPrefixes()
	if err != nil {
		t.Fatal(err)
	}
	for ip, want := range map[string]bool{"10.1.0.5": false, "192.168.2.3": false, "192.168.2.4": true, "fd10::4": false, "100.80.0.1": false, "10.2.0.1": true, "10.3.0.1": true, "10.4.0.1": true, "10.5.0.1": true, "127.0.0.1": false, "::1": false, "169.254.1.1": false, "224.0.0.251": false, "ff02::1": false, "fe80::1": false} {
		got := false
		for _, raw := range x {
			if netip.MustParsePrefix(raw).Contains(netip.MustParseAddr(ip)) {
				got = true
			}
		}
		if got != want {
			t.Errorf("excluded %s=%t", ip, got)
		}
	}
	settings, err := p.NetworkSettings()
	if err != nil || !settings.CapturePrivateRules || !slices.Contains(settings.IPv4IncludedRoutes, NERouteIPv4{"192.168.2.3", "255.255.255.255"}) {
		t.Fatal("missing explicit inclusion", err)
	}
	for _, ip := range []string{"127.0.0.1", "169.254.1.1", "224.0.0.251", "::1", "fe80::1", "ff02::1"} {
		if neIncludedContains(settings, ip) || neExcludedContains(settings, ip) {
			t.Fatalf("private rule capture must leave %s untouched by NE routes", ip)
		}
	}
	v.Rules = []model.Rule{{ID: "deny", Enabled: true, Route: "deny", DNSProfile: "dns", IPMatch: []string{"10.1.0.0/16"}}, v.Rules[len(v.Rules)-1]}
	rs := compiler.Compile(v, NewPlan(v).NECompilerOptions(t.TempDir())).SingBox["route"].(map[string]any)["rules"]
	raw, _ := json.Marshal(rs)
	deny := strings.LastIndex(string(raw), "10.1.0.0/16")
	fallback := strings.LastIndex(string(raw), "10.0.0.0/8")
	if deny < 0 || fallback <= deny {
		t.Fatalf("LAN fallback shadowed rule: %s", raw)
	}
}

func TestMacOSDNSFollowsBusinessRouteByDefault(t *testing.T) {
	value := validIntent()
	value.Nodes = append(value.Nodes, model.Node{ID: "n1", Enabled: true, Type: "socks", Server: "192.0.2.10", ServerPort: 1080})
	value.Routes = append(value.Routes, model.Route{ID: "via_proxy", Enabled: true, Kind: "single", Nodes: []string{"n1"}})
	value.Rules = []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: value.DNSProfiles[0].ID, Route: "via_proxy"}}
	for _, target := range []compiler.Target{NewPlan(value).CompilerTarget(), NewPlan(value).NECompilerTarget()} {
		bundle := compiler.Compile(value, compiler.Options{Target: target})
		found := false
		for _, raw := range bundle.SingBox["dns"].(map[string]any)["servers"].([]any) {
			if raw.(map[string]any)["detour"] == "steer-route-via_proxy" {
				found = true
			}
		}
		if !found {
			t.Fatalf("DNS does not follow the business route by default: %#v", bundle.SingBox["dns"])
		}
	}
}

func neIncludedContains(settings NENetworkSettings, rawIP string) bool {
	return neRoutesContain(settings.IPv4IncludedRoutes, settings.IPv6IncludedRoutes, rawIP)
}

func neExcludedContains(settings NENetworkSettings, rawIP string) bool {
	return neRoutesContain(settings.IPv4ExcludedRoutes, settings.IPv6ExcludedRoutes, rawIP)
}

func neRoutesContain(v4 []NERouteIPv4, v6 []NERouteIPv6, rawIP string) bool {
	ip := netip.MustParseAddr(rawIP)
	if ip.Is4() {
		for _, r := range v4 {
			dst := netip.MustParseAddr(r.DestinationAddress)
			maskAddr := netip.MustParseAddr(r.SubnetMask).As4()
			ones := 0
			for _, b := range maskAddr {
				for bit := 7; bit >= 0; bit-- {
					if b&(1<<bit) != 0 {
						ones++
					}
				}
			}
			if netip.PrefixFrom(dst, ones).Contains(ip) {
				return true
			}
		}
		return false
	}
	for _, r := range v6 {
		dst := netip.MustParseAddr(r.DestinationAddress)
		if netip.PrefixFrom(dst, r.NetworkPrefixLength).Contains(ip) {
			return true
		}
	}
	return false
}
