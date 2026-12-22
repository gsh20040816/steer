// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"net/netip"
	"net/url"
	"slices"
	"strings"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

// Underlay holds the infrastructure endpoints that must always bypass proxy
// capture and resolve via bootstrap DNS to prevent routing loops.
type Underlay struct {
	IPv4            []string `json:"ipv4,omitempty"`
	IPv6            []string `json:"ipv6,omitempty"`
	Domains         []string `json:"domains,omitempty"`
	WireGuardDomain []string `json:"wireguard_domains,omitempty"`
}

// CollectUnderlay extracts all server IPs and domains from bootstrap, enabled
// nodes, enabled WireGuard peers, direct DNS profiles, and declared
// infrastructure domains.
func CollectUnderlay(intent model.Intent) Underlay {
	return Target{}.collectUnderlay(intent)
}

func (target Target) collectUnderlay(intent model.Intent) Underlay {
	var v4, v6, domains, wgDomains []string
	wgSet := map[string]bool{}

	addHost := func(raw string, isWG bool) {
		host := strings.TrimSpace(raw)
		if host == "" {
			return
		}
		if addr, err := netip.ParseAddr(host); err == nil {
			addr = addr.Unmap()
			if addr.Is4() {
				v4 = append(v4, addr.String())
			} else {
				v6 = append(v6, addr.String())
			}
			return
		}
		lower := strings.ToLower(host)
		if isWG {
			wgDomains = append(wgDomains, lower)
			wgSet[lower] = true
			return
		}
		domains = append(domains, lower)
	}

	addHost(intent.Bootstrap.Server, false)

	nodes := indexNodes(intent.Nodes)
	activeNodes := map[string]bool{}
	for _, route := range intent.Routes {
		if !route.Enabled || route.Kind != "single" {
			continue
		}
		for _, nodeID := range route.PrimaryNodes() {
			activeNodes[nodeID] = true
		}
		for _, nodeID := range route.UDPNodePool() {
			activeNodes[nodeID] = true
		}
	}
	for nodeID := range activeNodes {
		node, ok := nodes[nodeID]
		if !ok || !node.Enabled || node.Type == "tor" {
			continue
		}
		addHost(node.Server, false)
	}
	for _, tunnel := range intent.WireGuardTunnels {
		if !tunnel.Enabled {
			continue
		}
		for _, peer := range tunnel.Peers {
			addHost(peer.Server, true)
		}
	}

	routes := indexRoutes(intent.Routes)
	profiles := indexDNSProfiles(intent.DNSProfiles)
	ruleSets := indexRuleSets(intent.RuleSets)
	for _, rule := range intent.Rules {
		if !rule.Enabled {
			continue
		}
		if routes[intent.DNSQueryRoute(rule.DNSProfile, rule.Route, target.FollowBusinessDNS)].Kind == "direct" {
			if group, ok := intent.DNSGroupFor(rule.DNSProfile, rule.Route); ok {
				for _, id := range group.ActiveMembers() {
					if profile, ok := profiles[id]; ok && profile.Enabled {
						addHost(profile.Server, false)
					}
				}
			} else {
				if profile, ok := profiles[rule.DNSProfile]; ok && profile.Enabled {
					addHost(profile.Server, false)
				}
			}
		}
		if !rule.Default {
			for _, rsID := range rule.RuleSet {
				rs, ok := ruleSets[rsID]
				if !ok || !rs.Enabled {
					continue
				}
				if rs.Detour == "" || routes[rs.Detour].Kind == "direct" {
					if parsed, err := url.Parse(rs.URL); err == nil {
						addHost(parsed.Hostname(), false)
					}
				}
			}
		}
	}
	for _, domain := range intent.Main.InfraDomains {
		addHost(domain, false)
	}

	// Deduplicate and keep WireGuard domains separate so they can use
	// disable_cache: true without duplicate DNS rules.
	filteredDomains := domains[:0]
	for _, d := range domains {
		if !wgSet[d] {
			filteredDomains = append(filteredDomains, d)
		}
	}

	sortAndCompact := func(values []string) []string {
		if len(values) == 0 {
			return nil
		}
		slices.Sort(values)
		return slices.Compact(values)
	}

	return Underlay{
		IPv4:            sortAndCompact(v4),
		IPv6:            sortAndCompact(v6),
		Domains:         sortAndCompact(filteredDomains),
		WireGuardDomain: sortAndCompact(wgDomains),
	}
}
