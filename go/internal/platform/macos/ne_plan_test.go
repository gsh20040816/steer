// SPDX-License-Identifier: GPL-3.0-or-later

package macos

import (
	"slices"
	"testing"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestNEPlanProjectsNetworkSettingsAndCarvesOutWireGuardFromPrivateExclusions(t *testing.T) {
	value := validIntent()
	// Without WireGuard, all RFC1918/CGNAT/link-local/multicast ranges are excluded in kernel.
	baseSettings, err := NewPlan(value).NetworkSettings()
	if err != nil {
		t.Fatalf("base NetworkSettings() failed: %v", err)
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
		{DestinationAddress: "fc00::", NetworkPrefixLength: 7},
	} {
		if !slices.Contains(baseSettings.IPv6ExcludedRoutes, expectedV6) {
			t.Fatalf("expected %v in IPv6 excluded routes for AirDrop/AWDL/mDNS safety, got %v", expectedV6, baseSettings.IPv6ExcludedRoutes)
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
	if slices.Contains(fullSettings.IPv6ExcludedRoutes, NERouteIPv6{DestinationAddress: "fc00::", NetworkPrefixLength: 7}) {
		t.Fatalf("full-tunnel WireGuard left fc00::/7 ULA exclusion in place")
	}
	if !slices.Contains(fullSettings.IPv4ExcludedRoutes, NERouteIPv4{DestinationAddress: "169.254.0.0", SubnetMask: "255.255.0.0"}) {
		t.Fatalf("full-tunnel WireGuard must preserve 169.254.0.0/16 link-local exclusion")
	}
	if !slices.Contains(fullSettings.IPv6ExcludedRoutes, NERouteIPv6{DestinationAddress: "fe80::", NetworkPrefixLength: 10}) {
		t.Fatalf("full-tunnel WireGuard must preserve fe80::/10 AirDrop/link-local exclusion")
	}
}
