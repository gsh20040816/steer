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
	// Without WireGuard, all RFC1918/CGNAT/link-local/multicast ranges are excluded in kernel.
	baseSettings, err := NewPlan(value).NetworkSettings()
	if err != nil {
		t.Fatalf("base NetworkSettings() failed: %v", err)
	}
	for _, split := range []NERouteIPv4{
		{DestinationAddress: "0.0.0.0", SubnetMask: "128.0.0.0"},
		{DestinationAddress: "128.0.0.0", SubnetMask: "128.0.0.0"},
	} {
		if !slices.Contains(baseSettings.IPv4IncludedRoutes, split) {
			t.Fatalf("expected IPv4 split route %v in NE included routes (keeping PrimaryRank=Never), got %v", split, baseSettings.IPv4IncludedRoutes)
		}
	}
	for _, split := range []NERouteIPv6{
		{DestinationAddress: "::", NetworkPrefixLength: 1},
		{DestinationAddress: "8000::", NetworkPrefixLength: 1},
	} {
		if !slices.Contains(baseSettings.IPv6IncludedRoutes, split) {
			t.Fatalf("expected IPv6 split route %v in NE included routes (keeping PrimaryRank=Never), got %v", split, baseSettings.IPv6IncludedRoutes)
		}
	}
	if slices.Contains(baseSettings.IPv4IncludedRoutes, NERouteIPv4{DestinationAddress: "0.0.0.0", SubnetMask: "0.0.0.0"}) {
		t.Fatalf("NE IPv4 included routes must not use 0.0.0.0/0 (triggers PrimaryRank=First / enforceRoutes NECP denials)")
	}
	if slices.Contains(baseSettings.IPv6IncludedRoutes, NERouteIPv6{DestinationAddress: "::", NetworkPrefixLength: 0}) {
		t.Fatalf("NE IPv6 included routes must not use ::/0 (triggers PrimaryRank=First / enforceRoutes NECP denials)")
	}
	if slices.Contains(baseSettings.DNSServers, baseSettings.TunnelRemoteAddress) {
		t.Fatalf("TunnelRemoteAddress %s must not collide with DNSServers %v", baseSettings.TunnelRemoteAddress, baseSettings.DNSServers)
	}
	for _, expected := range []NERouteIPv4{
		{DestinationAddress: "10.0.0.0", SubnetMask: "255.0.0.0"},
		{DestinationAddress: "172.16.0.0", SubnetMask: "255.240.0.0"},
		{DestinationAddress: "192.168.0.0", SubnetMask: "255.255.0.0"},
		{DestinationAddress: "100.64.0.0", SubnetMask: "255.192.0.0"},
		{DestinationAddress: "169.254.0.0", SubnetMask: "255.255.0.0"},
		{DestinationAddress: "224.0.0.0", SubnetMask: "224.0.0.0"},
	} {
		if !slices.Contains(baseSettings.IPv4ExcludedRoutes, expected) {
			t.Fatalf("expected %v in excluded routes for LAN/AirDrop/CaptivePortal safety, got %v", expected, baseSettings.IPv4ExcludedRoutes)
		}
	}
	for _, expectedV6 := range []NERouteIPv6{
		{DestinationAddress: "fe80::", NetworkPrefixLength: 10},
		{DestinationAddress: "ff00::", NetworkPrefixLength: 8},
	} {
		if !slices.Contains(baseSettings.IPv6ExcludedRoutes, expectedV6) {
			t.Fatalf("expected %v in IPv6 excluded routes for AirDrop/AWDL/mDNS safety, got %v", expectedV6, baseSettings.IPv6ExcludedRoutes)
		}
	}
	// ULA fc00::/7 must remain excluded for LAN safety while carving out the
	// TUN's own IPv6 subnet (fdfe:dcba:9876::/126) so IPv6 DNS reaches utun,
	// and wildcard addresses 0.0.0.0 and :: must never be excluded.
	for _, addr := range []string{"fc00::1", "fd12:3456::1", "fdfe:dcba:9876::4"} {
		if !neExcludedContains(baseSettings, addr) {
			t.Fatalf("expected ULA address %s to remain excluded in NE settings", addr)
		}
	}
	for _, mustNotExclude := range []string{
		"0.0.0.0", "0.1.2.3", "::",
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
	// loopback, and multicast excluded for AirDrop/Bonjour safety.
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
	}
	if !slices.Contains(fullSettings.IPv4ExcludedRoutes, NERouteIPv4{DestinationAddress: "169.254.0.0", SubnetMask: "255.255.0.0"}) {
		t.Fatalf("full-tunnel WireGuard must preserve 169.254.0.0/16 link-local exclusion")
	}
	if !slices.Contains(fullSettings.IPv6ExcludedRoutes, NERouteIPv6{DestinationAddress: "fe80::", NetworkPrefixLength: 10}) {
		t.Fatalf("full-tunnel WireGuard must preserve fe80::/10 AirDrop/link-local exclusion")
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
	for ip, want := range map[string]bool{"10.1.0.5": false, "192.168.2.3": false, "192.168.2.4": true, "fd10::4": false, "100.80.0.1": false, "10.2.0.1": true, "10.3.0.1": true, "10.4.0.1": true, "10.5.0.1": true, "127.0.0.1": true, "169.254.1.1": true, "ff02::1": true, "fe80::1": true} {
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

func neExcludedContains(settings NENetworkSettings, rawIP string) bool {
	ip := netip.MustParseAddr(rawIP)
	if ip.Is4() {
		for _, r := range settings.IPv4ExcludedRoutes {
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
	for _, r := range settings.IPv6ExcludedRoutes {
		dst := netip.MustParseAddr(r.DestinationAddress)
		if netip.PrefixFrom(dst, r.NetworkPrefixLength).Contains(ip) {
			return true
		}
	}
	return false
}
