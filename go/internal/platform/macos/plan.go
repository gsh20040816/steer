// SPDX-License-Identifier: GPL-3.0-or-later

// Package macos contains the launchd platform contract for the supported
// macOS runtime. The Swift GUI remains a frontend: launchd starts the external
// sing-box binary and this package owns only its deterministic TUN plan.
package macos

import (
	"go4.org/netipx"
	"net/netip"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
)

const TunMTU = 9000

const DefaultGeoDataDirectory = "/Library/Application Support/Steer/geodata-seed"

var defaultRouteAddress = []string{"0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"}

var privateRouteAddress = []string{
	"10.0.0.0/8", "100.64.0.0/10", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7",
}

var routeExcludeIPv4 = []string{
	"0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "192.0.2.0/24", "192.88.99.0/24",
	"198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
}

var routeExcludeIPv6 = []string{
	"::/128", "::1/128", "::ffff:0:0/96", "64:ff9b:1::/48", "100::/64", "100:0:0:1::/64",
	"2001:db8::/32", "2002::/16", "3fff::/20", "5f00::/16", "fe80::/10", "ff00::/8",
}

type Plan struct {
	PrivateRuleRoutes    []string  `json:"private_rule_routes,omitempty"`
	WireGuardRoutes      []string  `json:"wireguard_routes,omitempty"`
	WireGuardDefaultIPv4 bool      `json:"wireguard_default_ipv4,omitempty"`
	WireGuardDefaultIPv6 bool      `json:"wireguard_default_ipv6,omitempty"`
	SchemaVersion        int       `json:"schema_version"`
	Resources            Resources `json:"resources"`
}

type Resources struct {
	TunAddresses []string `json:"tun_addresses"`
}

// Only explicit destination IPs/CIDRs intended for the TUN may claim LAN
// space. A default route, a source address or a listener-specific rule must
// never turn into a system-wide exception.
func privateRuleRoutes(v model.Intent) []string {
	active := make(map[string]bool)
	for _, r := range v.Routes {
		active[r.ID] = r.Enabled && r.Kind != "direct"
	}
	var private, claims netipx.IPSetBuilder
	for _, raw := range privateRouteAddress {
		private.AddPrefix(netip.MustParsePrefix(raw))
	}
	allowed, _ := private.IPSet()
	for _, rule := range v.Rules {
		if !rule.Enabled || rule.Default || !active[rule.Route] || len(rule.Inbound) != 0 {
			continue
		}
		for _, raw := range rule.IPMatch {
			p, err := netip.ParsePrefix(raw)
			if err != nil {
				ip, err := netip.ParseAddr(raw)
				if err != nil {
					continue
				}
				p = netip.PrefixFrom(ip, ip.BitLen())
			}
			if allowed.ContainsPrefix(p.Masked()) {
				claims.AddPrefix(p.Masked())
			}
		}
	}
	set, _ := claims.IPSet()
	var result []string
	for _, p := range set.Prefixes() {
		result = append(result, p.String())
	}
	return result
}

func NewPlan(intent model.Intent) Plan {
	var prefixes []string
	var defaultV4, defaultV6 bool
	seen := map[string]bool{}
	for _, t := range intent.WireGuardTunnels {
		if t.Enabled {
			for _, p := range t.AllowedPrefixes() {
				switch p {
				case "0.0.0.0/0":
					defaultV4 = true
				case "::/0":
					defaultV6 = true
				default:
					if !seen[p] {
						prefixes = append(prefixes, p)
						seen[p] = true
					}
				}
			}
		}
	}
	return Plan{
		PrivateRuleRoutes:    privateRuleRoutes(intent),
		WireGuardRoutes:      prefixes,
		WireGuardDefaultIPv4: defaultV4,
		WireGuardDefaultIPv6: defaultV6,
		SchemaVersion:        3,
		Resources: Resources{
			TunAddresses: []string{"198.18.0.1/30", "fdfe:dcba:9876::1/126"},
		},
	}
}

// CompilerTarget is the supported no-Apple-Developer runtime path. sing-box
// owns the Darwin utun device and auto_route; macOS does not use Linux's
// auto_redirect, nftables, or pf. System DNS is managed by the supervisor;
// extra private routes are unnecessary. Private packets that do enter TUN
// are sent Direct after the explicit port-53 rule.
func (plan Plan) CompilerTarget() compiler.Target {
	routes := append(append([]string{}, defaultRouteAddress...), plan.WireGuardRoutes...)
	excluded := append(append([]string{}, routeExcludeIPv4...), routeExcludeIPv6...)
	return compiler.Target{
		FollowBusinessDNS: true,
		TUNAddresses:      append([]string{}, plan.Resources.TunAddresses...),
		Inbounds: []any{
			map[string]any{
				"type": "tun", "tag": "steer-tun", "address": plan.Resources.TunAddresses,
				"mtu": TunMTU, "dns_mode": "hijack", "auto_route": true, "stack": "system",
				"route_address": routes, "route_exclude_address": excluded,
			},
		},
		DNSCapture:           compiler.DNSCapture{Mode: compiler.DNSCaptureTUNPort53Hijack, InboundTags: []string{"steer-tun"}},
		SniffInboundTags:     []string{"steer-tun"},
		DirectRouteAddress:   append([]string{}, privateRouteAddress...),
		ICMPDirectFallback:   true,
		RequiredCapabilities: []string{"tun", "auto_route"},
	}
}

func (plan Plan) CompilerOptions(stateDirectory string, geoDataDirectory ...string) compiler.Options {
	seedDirectory := DefaultGeoDataDirectory
	if len(geoDataDirectory) > 0 && geoDataDirectory[0] != "" {
		seedDirectory = geoDataDirectory[0]
	}
	return compiler.Options{StateDirectory: stateDirectory, GeoDataDirectory: seedDirectory, Target: plan.CompilerTarget()}
}
