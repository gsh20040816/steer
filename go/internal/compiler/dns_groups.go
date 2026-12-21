// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"maps"
	"strconv"
	"strings"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

type groupPlan struct {
	group   model.DNSGroup
	servers []string
}

// Keep sing-box JSON portable. No custom DNS transport or out-of-process
// proxy: evaluate/respond/race are native sing-box 1.14 actions.
func lowerDNSGroups(v model.Intent, original, rules []any, final string) ([]any, []any, string) {
	routes, profiles := indexRoutes(v.Routes), indexDNSProfiles(v.DNSProfiles)
	groups := map[string]model.DNSGroup{}
	for _, g := range v.Main.DNSGroups {
		groups[dnsPathTag(g.Profile, g.Route)] = g
	}
	plans := map[string]groupPlan{}
	var servers []any
	for _, raw := range original {
		tag, _ := raw.(map[string]any)["tag"].(string)
		g, ok := groups[tag]
		if !ok || len(g.Members) == 0 {
			servers = append(servers, raw)
			continue
		}
		plan := groupPlan{group: g}
		exit := routes[g.Outbound()]
		for j, id := range g.ActiveMembers() {
			member := profiles[id]
			path := DNSPath{Profile: id, Route: exit.ID, Tag: tag}
			obj := compileDNSPath(member, exit, path, v.Bootstrap.Strategy)
			if g.Node != "" && len(exit.PrimaryNodes()) > 1 {
				obj["detour"] = routeMemberTag(exit.ID, g.Node)
			}
			// Isolate persistent cache entries across edits to either the
			// resolver, route, or policy, even when their IDs stay the same.
			name := tag + "-pool-" + digestValue([]any{obj, g})[:16] + "-" + strconv.Itoa(j)
			obj["tag"] = name
			servers = append(servers, obj)
			plan.servers = append(plan.servers, name)
		}
		plans[tag] = plan
	}
	var out []any
	for i, raw := range rules {
		rule := raw.(map[string]any)
		server, _ := rule["server"].(string)
		plan, ok := plans[server]
		if !ok || rule["action"] != "route" {
			out = append(out, rule)
			continue
		}
		match := maps.Clone(rule)
		delete(match, "server")
		delete(match, "action")
		out = append(out, plan.rules(match, "g"+strconv.Itoa(i))...)
	}
	if plan, ok := plans[final]; ok {
		out = append(out, plan.rules(map[string]any{}, "default")...)
		final = plan.servers[0]
	}
	return servers, out, final
}

// The macOS local suffix fallback belongs before a synthetic default group.
func DNSDefaultIndex(rules []any, final string) int {
	if strings.Contains(final, "-pool-") {
		for i, r := range rules {
			obj, _ := r.(map[string]any)
			if obj["tag"] == "default-0" || (obj["server"] == final && obj["action"] == "route" && !hasDNSMatch(obj)) {
				if i > 0 {
					prev, _ := rules[i-1].(map[string]any)
					if prev["action"] == "predefined" && prev["query_type"] != nil && len(prev) == 3 {
						return i - 1
					}
				}
				return i
			}
		}
	}
	return len(rules)
}

func hasDNSMatch(obj map[string]any) bool {
	for k := range obj {
		switch k {
		case "action", "server", "disable_cache", "disable_optimistic_cache", "rewrite_ttl", "timeout":
		default:
			return true
		}
	}
	return false
}

func (p groupPlan) rules(match map[string]any, id string) []any {
	var out []any
	g := p.group
	if g.Family != "" {
		skip := "AAAA"
		if g.Family == "ipv6" {
			skip = "A"
		}
		pred := map[string]any{"query_type": []string{skip}}
		if len(match) > 0 {
			pred = combine([]map[string]any{match, pred}, "and")
		}
		pred["action"] = "predefined"
		pred["rcode"] = "NOERROR"
		out = append(out, pred)
	}
	var checks []any
	var negatives []any
	for j, tag := range p.servers {
		r := maps.Clone(match)
		r["server"] = tag
		if g.Cache == "off" {
			r["disable_cache"] = true
		}
		if g.Cache == "fresh" {
			r["disable_optimistic_cache"] = true
		}
		if g.TimeoutMS > 0 {
			r["timeout"] = strconv.Itoa(g.TimeoutMS) + "ms"
		}
		if g.TTL > 0 {
			r["rewrite_ttl"] = g.TTL
		}
		if g.Strategy == "manual" {
			r["action"] = "route"
			return append(out, r)
		}
		ref := id + "-" + strconv.Itoa(j)
		r["action"] = "evaluate"
		r["tag"] = ref
		out = append(out, r)
		accept := map[string]any{"match_response": ref, "response_rcode": "NOERROR", "action": "respond"}
		negative := map[string]any{"match_response": ref, "response_rcode": "NXDOMAIN", "action": "respond"}
		if g.Strategy == "race" {
			accept["race"] = true
			checks = append(checks, accept)
			negatives = append(negatives, negative)
		} else {
			// Sequential: never disclose a name to a backup on valid NXDOMAIN.
			out = append(out, accept, negative)
		}
	}
	out = append(out, checks...)
	out = append(out, negatives...)
	// Failure must stop here, including on a private suffix. The original
	// predicate is essential: unrelated names must continue down the chain.
	stop := maps.Clone(match)
	stop["action"] = "predefined"
	stop["rcode"] = "SERVFAIL"
	return append(out, stop)
}
