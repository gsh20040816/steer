// SPDX-License-Identifier: GPL-3.0-or-later

package macos

import (
	"fmt"
	"net"
	"net/netip"
	"slices"

	"github.com/steer-org/steer/go/internal/compiler"
	"go4.org/netipx"
)

// NETunMTU stays within Darwin Network Extension's 4096-byte page minus utun
// headroom (4096 - 32 = 4064); larger MTUs degrade throughput under NE.
const NETunMTU = 4064

// neDefaultRouteAddress covers all routable IPv4 (1.0.0.0..255.255.255.255)
// and IPv6 (0100::..ffff::) space without matching 0.0.0.0/8 or ::/8.
// Leaving 0.0.0.0 and :: out of BOTH includedRoutes and excludedRoutes:
//  1. keeps PrimaryRank = Never (avoiding PrimaryRank = First / enforceRoutes
//     NECP denials),
//  2. lets macOS nesessionmanager and NWPathMonitor unconstrained (<NULL>)
//     path lookups resolve to the real physical interface (en0) instead of
//     flapping primary physical/Wi-Fi interface to utun => (null), and
//  3. avoids installing 0.0.0.0/8 or ::/127 NECP exclusion routes that hijack
//     wildcard-bound sockets (bind("0.0.0.0", 0) / bind("::", 0)) onto en0.
var neDefaultRouteAddress = []string{
	"1.0.0.0/8",
	"2.0.0.0/7",
	"4.0.0.0/6",
	"8.0.0.0/5",
	"16.0.0.0/4",
	"32.0.0.0/3",
	"64.0.0.0/3",
	"96.0.0.0/4",
	"112.0.0.0/5",
	"120.0.0.0/6",
	"124.0.0.0/7",
	"126.0.0.0/8",
	"128.0.0.0/1",
	"100::/8",
	"200::/7",
	"400::/6",
	"800::/5",
	"1000::/4",
	"2000::/3",
	"4000::/2",
	"8000::/1",
}

// neTunnelRemoteAddress is a non-routable documentation placeholder (RFC 5737
// TEST-NET-1) that never collides with the TUN's local address (198.18.0.1) or
// DNS server (198.18.0.2).
const neTunnelRemoteAddress = "192.0.2.1"

// neRouteExcludeIPv4 omits 0.0.0.0/8 and 127.0.0.0/8: installing 0.0.0.0/8 in
// NEIPv4Settings excludedRoutes causes macOS NECP to divert wildcard-bound
// sockets (bind("0.0.0.0", 0), e.g. Chromium/Electron, dig, nslookup) directly
// onto the physical interface instead of utun, and macOS owns lo0 for
// 127.0.0.0/8 (already absent from neDefaultRouteAddress).
var neRouteExcludeIPv4 = []string{
	"169.254.0.0/16", "192.0.2.0/24", "192.88.99.0/24",
	"198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
}

// neRouteExcludeIPv6 omits ::/128 and ::1/128: installing ::/128 (or ::/127
// coalesced with ::1/128) in NEIPv6Settings excludedRoutes causes macOS NECP to
// divert IPv6 wildcard-bound sockets (bind("::", 0)) onto the physical
// interface, and macOS owns lo0 for ::1/128 (already absent from
// neDefaultRouteAddress).
var neRouteExcludeIPv6 = []string{
	"::ffff:0:0/96", "64:ff9b:1::/48", "100::/64", "100:0:0:1::/64",
	"2001:db8::/32", "2002::/16", "3fff::/20", "5f00::/16", "fe80::/10", "ff00::/8",
}

const LocalDHCPDNSServerTag = "steer-dns-local-dhcp"

var CaptivePortalDomains = []string{
	"captive.apple.com",
	"netcts.cdn-apple.com",
}

var LocalBypassDomainSuffixes = []string{
	".local",
	".lan",
	".home.arpa",
}

type NERouteIPv4 struct {
	DestinationAddress string `json:"destination_address"`
	SubnetMask         string `json:"subnet_mask"`
}

type NERouteIPv6 struct {
	DestinationAddress  string `json:"destination_address"`
	NetworkPrefixLength int    `json:"network_prefix_length"`
}

// NENetworkSettings is the deterministic projection of Plan into Apple's
// NEPacketTunnelNetworkSettings model.
type NENetworkSettings struct {
	CapturePrivateRules bool          `json:"capture_private_rules,omitempty"`
	TunnelRemoteAddress string        `json:"tunnel_remote_address"`
	MTU                 int           `json:"mtu"`
	IPv4Addresses       []string      `json:"ipv4_addresses"`
	IPv4SubnetMasks     []string      `json:"ipv4_subnet_masks"`
	IPv4IncludedRoutes  []NERouteIPv4 `json:"ipv4_included_routes"`
	IPv4ExcludedRoutes  []NERouteIPv4 `json:"ipv4_excluded_routes"`
	IPv6Addresses       []string      `json:"ipv6_addresses"`
	IPv6PrefixLengths   []int         `json:"ipv6_prefix_lengths"`
	IPv6IncludedRoutes  []NERouteIPv6 `json:"ipv6_included_routes"`
	IPv6ExcludedRoutes  []NERouteIPv6 `json:"ipv6_excluded_routes"`
	DNSServers          []string      `json:"dns_servers"`
	MatchDomains        []string      `json:"match_domains"`
}

// NECompilerTarget lowers the macOS plan for an embedded sing-box instance
// running inside NEPacketTunnelProvider. Network Extension configures routes,
// addresses, MTU, and system DNS externally via setTunnelNetworkSettings, so
// auto_route is disabled while port-53 DNS hijack, private direct fallback,
// and ICMP policy remain identical.
func (plan Plan) NECompilerTarget() compiler.Target {
	return compiler.Target{
		TUNAddresses: append([]string{}, plan.Resources.TunAddresses...),
		Inbounds: []any{
			map[string]any{
				"type": "tun", "tag": "steer-tun", "address": plan.Resources.TunAddresses,
				"mtu": NETunMTU, "dns_mode": "hijack", "auto_route": false, "stack": "system",
			},
		},
		DNSCapture:           compiler.DNSCapture{Mode: compiler.DNSCaptureTUNPort53Hijack, InboundTags: []string{"steer-tun"}},
		SniffInboundTags:     []string{"steer-tun"},
		PrivateRulesFirst:    len(plan.PrivateRuleRoutes) > 0,
		DirectRouteAddress:   append([]string{}, privateRouteAddress...),
		ICMPDirectFallback:   true,
		RequiredCapabilities: []string{"tun"},
	}
}

func (plan Plan) NECompilerOptions(stateDirectory string, geoDataDirectory ...string) compiler.Options {
	seedDirectory := DefaultGeoDataDirectory
	if len(geoDataDirectory) > 0 && geoDataDirectory[0] != "" {
		seedDirectory = geoDataDirectory[0]
	}
	target := plan.NECompilerTarget()
	target.LocalGeoDirectory = seedDirectory
	return compiler.Options{
		StateDirectory:   stateDirectory,
		GeoDataDirectory: seedDirectory,
		Target:           target,
	}
}

// computeExcludedPrefixes excludes reserved, link-local, multicast (Bonjour/mDNS/AirDrop),
// and RFC1918/CGNAT/ULA private LAN subnets (such as hotel/campus captive portal gateways)
// directly in the macOS kernel routing table, while carving out explicit rule destinations and WireGuard AllowedIPs
// (including full-tunnel 0.0.0.0/0 or ::/0 claims over private/ULA space, without ever removing
// loopback, link-local, or multicast exclusions needed by AirDrop/Bonjour).
func (plan Plan) computeExcludedPrefixes() ([]string, error) {
	var privateBuilder netipx.IPSetBuilder
	for _, raw := range privateRouteAddress {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return nil, fmt.Errorf("parse private prefix %q: %w", raw, err)
		}
		if prefix.Addr().Is4() && plan.WireGuardDefaultIPv4 {
			continue
		}
		if prefix.Addr().Is6() && plan.WireGuardDefaultIPv6 {
			continue
		}
		privateBuilder.AddPrefix(prefix.Masked())
	}
	for _, wgRaw := range append(append([]string{}, plan.WireGuardRoutes...), plan.PrivateRuleRoutes...) {
		prefix, err := netip.ParsePrefix(wgRaw)
		if err != nil {
			return nil, fmt.Errorf("parse claimed route %q: %w", wgRaw, err)
		}
		privateBuilder.RemovePrefix(prefix.Masked())
	}
	privateSet, err := privateBuilder.IPSet()
	if err != nil {
		return nil, fmt.Errorf("build NE private excluded IPSet: %w", err)
	}

	var builder netipx.IPSetBuilder
	builder.AddSet(privateSet)
	for _, group := range [][]string{neRouteExcludeIPv4, neRouteExcludeIPv6} {
		for _, raw := range group {
			prefix, err := netip.ParsePrefix(raw)
			if err != nil {
				return nil, fmt.Errorf("parse excluded prefix %q: %w", raw, err)
			}
			builder.AddPrefix(prefix.Masked())
		}
	}
	// Never exclude the TUN's own subnets (e.g. 198.18.0.0/30 and
	// fdfe:dcba:9876::/126 inside fc00::/7); otherwise macOS NECP diverts
	// queries to the TUN DNS servers (198.18.0.2 / fdfe:dcba:9876::2) onto
	// the physical interface instead of utun.
	for _, raw := range plan.Resources.TunAddresses {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return nil, fmt.Errorf("parse TUN address %q: %w", raw, err)
		}
		builder.RemovePrefix(prefix.Masked())
	}
	ipSet, err := builder.IPSet()
	if err != nil {
		return nil, fmt.Errorf("build NE excluded IPSet: %w", err)
	}
	prefixes := ipSet.Prefixes()
	out := make([]string, 0, len(prefixes))
	for _, p := range prefixes {
		out = append(out, p.String())
	}
	return out, nil
}

func (plan Plan) NetworkSettings() (NENetworkSettings, error) {
	settings := NENetworkSettings{
		CapturePrivateRules: len(plan.PrivateRuleRoutes) > 0,
		TunnelRemoteAddress: neTunnelRemoteAddress,
		MTU:                 NETunMTU,
		IPv4Addresses:       []string{},
		IPv4SubnetMasks:     []string{},
		IPv4IncludedRoutes:  []NERouteIPv4{},
		IPv4ExcludedRoutes:  []NERouteIPv4{},
		IPv6Addresses:       []string{},
		IPv6PrefixLengths:   []int{},
		IPv6IncludedRoutes:  []NERouteIPv6{},
		IPv6ExcludedRoutes:  []NERouteIPv6{},
		DNSServers:          append([]string{}, SystemDNSServers...),
		MatchDomains:        []string{""},
	}

	for _, raw := range plan.Resources.TunAddresses {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return NENetworkSettings{}, fmt.Errorf("parse TUN address %q: %w", raw, err)
		}
		if prefix.Addr().Is4() {
			settings.IPv4Addresses = append(settings.IPv4Addresses, prefix.Addr().String())
			settings.IPv4SubnetMasks = append(settings.IPv4SubnetMasks, ipv4MaskString(prefix.Bits()))
		} else {
			settings.IPv6Addresses = append(settings.IPv6Addresses, prefix.Addr().String())
			settings.IPv6PrefixLengths = append(settings.IPv6PrefixLengths, prefix.Bits())
		}
	}

	included := append(append([]string{}, neDefaultRouteAddress...), plan.WireGuardRoutes...)
	for _, p := range plan.PrivateRuleRoutes {
		if !slices.Contains(included, p) {
			included = append(included, p)
		}
	}
	for _, raw := range included {
		if err := appendNERoute(&settings.IPv4IncludedRoutes, &settings.IPv6IncludedRoutes, raw); err != nil {
			return NENetworkSettings{}, err
		}
	}

	excluded, err := plan.computeExcludedPrefixes()
	if err != nil {
		return NENetworkSettings{}, err
	}
	for _, raw := range excluded {
		if err := appendNERoute(&settings.IPv4ExcludedRoutes, &settings.IPv6ExcludedRoutes, raw); err != nil {
			return NENetworkSettings{}, err
		}
	}
	return settings, nil
}

// InjectNECaptiveAndLocalRules augments a compiled sing-box configuration so
// unscoped Captive Portal probes (captive.apple.com, netcts.cdn-apple.com)
// resolve via the physical interface's scoped DHCP DNS (`type: local`) and
// egress Direct before user proxy rules, while local mDNS/LAN suffixes
// (.local, and .lan/.home.arpa when no WireGuard tunnel is active) fall back
// to local DHCP DNS + Direct only if no explicit user rule matched them first.
func InjectNECaptiveAndLocalRules(singBox map[string]any, directOutboundTag string) {
	if singBox == nil || directOutboundTag == "" {
		return
	}
	endpoints, _ := singBox["endpoints"].([]any)
	fallbackSuffixes := []string{".local"}
	if len(endpoints) == 0 {
		fallbackSuffixes = append([]string(nil), LocalBypassDomainSuffixes...)
	}

	if dnsMap, _ := singBox["dns"].(map[string]any); dnsMap != nil {
		servers, _ := dnsMap["servers"].([]any)
		dnsMap["servers"] = append(servers, map[string]any{
			"type":      "local",
			"tag":       LocalDHCPDNSServerTag,
			"prefer_go": true,
		})
		dnsRules, _ := dnsMap["rules"].([]any)
		captiveDNS := map[string]any{
			"domain":        append([]string(nil), CaptivePortalDomains...),
			"action":        "route",
			"server":        LocalDHCPDNSServerTag,
			"disable_cache": true,
		}
		localFallbackDNS := map[string]any{
			"domain_suffix": fallbackSuffixes,
			"action":        "route",
			"server":        LocalDHCPDNSServerTag,
			"disable_cache": true,
		}
		updatedDNS := make([]any, 0, len(dnsRules)+2)
		updatedDNS = append(updatedDNS, captiveDNS)
		final, _ := dnsMap["final"].(string)
		before := compiler.DNSDefaultIndex(dnsRules, final)
		updatedDNS = append(updatedDNS, dnsRules[:before]...)
		updatedDNS = append(updatedDNS, localFallbackDNS)
		updatedDNS = append(updatedDNS, dnsRules[before:]...)
		dnsMap["rules"] = updatedDNS
	}

	if routeMap, _ := singBox["route"].(map[string]any); routeMap != nil {
		rules, _ := routeMap["rules"].([]any)
		captiveRoute := map[string]any{
			"domain":   append([]string(nil), CaptivePortalDomains...),
			"action":   "route",
			"outbound": directOutboundTag,
		}
		localFallbackRoute := map[string]any{
			"domain_suffix": fallbackSuffixes,
			"action":        "route",
			"outbound":      directOutboundTag,
		}
		// Insert captive probe rule right after sniff/resolve, and append local
		// suffix fallback after all user rules (before route.final).
		insertIdx := 0
		for i, raw := range rules {
			if m, ok := raw.(map[string]any); ok && m["action"] == "resolve" {
				insertIdx = i + 1
				break
			}
		}
		updated := make([]any, 0, len(rules)+2)
		updated = append(updated, rules[:insertIdx]...)
		updated = append(updated, captiveRoute)
		updated = append(updated, rules[insertIdx:]...)
		updated = append(updated, localFallbackRoute)
		routeMap["rules"] = updated
	}
}

func appendNERoute(v4 *[]NERouteIPv4, v6 *[]NERouteIPv6, raw string) error {
	prefix, err := netip.ParsePrefix(raw)
	if err != nil {
		return fmt.Errorf("parse NE route prefix %q: %w", raw, err)
	}
	masked := prefix.Masked()
	if masked.Addr().Is4() {
		*v4 = append(*v4, NERouteIPv4{
			DestinationAddress: masked.Addr().String(),
			SubnetMask:         ipv4MaskString(masked.Bits()),
		})
	} else {
		*v6 = append(*v6, NERouteIPv6{
			DestinationAddress:  masked.Addr().String(),
			NetworkPrefixLength: masked.Bits(),
		})
	}
	return nil
}

func ipv4MaskString(bits int) string {
	mask := net.CIDRMask(bits, 32)
	return net.IP(mask).String()
}
