// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import model "github.com/gsh20040816/steer/go/internal/intent"

type compiledICMPRule struct {
	match    map[string]any
	action   string
	outbound string
}

// compileICMPRules routes ICMP entering TUN before sniff/resolve/proxy rules
// so TCP/UDP proxy outbounds never synthesize fake local echo replies, while
// preserving L3 WireGuard and reject policy ordering.
func compileICMPRules(intent model.Intent, directID string) []any {
	routes := indexRoutes(intent.Routes)
	resolveAction := func(routeID string) (string, string) {
		switch routes[routeID].Kind {
		case "block":
			return "reject", ""
		case "selector":
			for _, id := range routes[routeID].Members {
				if routes[id].Kind == "single" {
					return "route", routeTag(directID)
				}
			}
			return "route", routeTag(routeID)
		case "wireguard":
			return "route", routeTag(routeID)
		default:
			return "route", routeTag(directID)
		}
	}

	var entries []compiledICMPRule
	var defaultRule *model.Rule
	for _, rule := range intent.Rules {
		if !rule.Enabled {
			continue
		}
		if rule.Default {
			copy := rule
			defaultRule = &copy
			continue
		}
		if len(rule.Inbound) > 0 || len(rule.Port) > 0 || len(rule.PortRange) > 0 || len(rule.Protocol) > 0 || len(rule.Network) > 0 {
			continue
		}
		action, outbound := resolveAction(rule.Route)
		match := map[string]any{"network": []string{"icmp"}}
		if conditions := compileRuleMatch(rule, false); len(conditions) > 0 {
			match = combine([]map[string]any{match, conditions}, "and")
		}
		entries = append(entries, compiledICMPRule{match: match, action: action, outbound: outbound})
	}

	fallbackAction, fallbackOutbound := "route", routeTag(directID)
	if defaultRule != nil {
		fallbackAction, fallbackOutbound = resolveAction(defaultRule.Route)
	}

	// Trailing specific rules with the same outcome as the unconditional fallback
	// are redundant unless an earlier different-outcome rule follows them.
	for len(entries) > 0 {
		last := entries[len(entries)-1]
		if last.action != fallbackAction || last.outbound != fallbackOutbound {
			break
		}
		entries = entries[:len(entries)-1]
	}

	out := make([]any, 0, len(entries)+1)
	for _, entry := range entries {
		rule := entry.match
		rule["action"] = entry.action
		if entry.outbound != "" {
			rule["outbound"] = entry.outbound
		}
		out = append(out, rule)
	}
	fallback := map[string]any{"network": []string{"icmp"}, "action": fallbackAction}
	if fallbackOutbound != "" {
		fallback["outbound"] = fallbackOutbound
	}
	return append(out, fallback)
}
