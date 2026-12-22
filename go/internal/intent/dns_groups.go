// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import "slices"

// A group is a local overlay on a compiled DNS path. Subscription refreshes
// replace profiles and rules, never the user's choice of resolvers/egress.
type DNSGroup struct {
	Profile   string   `json:"profile"`
	Route     string   `json:"route"`
	Members   []string `json:"members"`        // ordered, first is manual/primary
	Strategy  string   `json:"strategy"`       // manual, fallback or race
	Exit      string   `json:"exit,omitempty"` // empty = follow route
	Node      string   `json:"node,omitempty"`
	Cache     string   `json:"cache,omitempty"` // "" = inherit, fresh, off
	TimeoutMS int      `json:"timeout_ms,omitempty"`
	TTL       int      `json:"ttl,omitempty"`
	Family    string   `json:"family,omitempty"` // "" = both, ipv4 or ipv6
}

func (g DNSGroup) Outbound() string {
	if g.Exit != "" {
		return g.Exit
	}
	return g.Route
}

func (g DNSGroup) ActiveMembers() []string {
	if g.Strategy == "manual" && len(g.Members) > 0 {
		return g.Members[:1]
	}
	return g.Members
}

func (v Intent) DNSGroupFor(profile, route string) (DNSGroup, bool) {
	for _, g := range v.Main.DNSGroups {
		if g.Profile == profile && g.Route == route {
			return g, true
		}
	}
	return DNSGroup{}, false
}

// DNSQueryRoute: local overlay > explicit profile detour > platform default.
// A block action is not a transport; do not turn it into a DNS detour.
func (v Intent) DNSQueryRoute(profile, businessRoute string, followBusiness bool) string {
	if group, ok := v.DNSGroupFor(profile, businessRoute); ok {
		return group.Outbound()
	}
	for _, item := range v.DNSProfiles {
		if item.ID == profile && item.QueryRoute != "" {
			return item.QueryRoute
		}
	}
	direct := ""
	for _, route := range v.Routes {
		if !route.Enabled {
			continue
		}
		if followBusiness && route.ID == businessRoute && route.Kind != "block" {
			return route.ID
		}
		if route.Kind == "direct" && direct == "" {
			direct = route.ID
		}
	}
	return direct
}

func validateDNSGroups(v Intent, profiles map[string]DNSProfile, routes map[string]Route, fail issueFn) {
	seen := map[[2]string]bool{}
	paths := map[[2]string]bool{}
	for _, r := range v.Rules {
		if r.Enabled {
			paths[[2]string{r.DNSProfile, r.Route}] = true
		}
	}
	for _, g := range v.Main.DNSGroups {
		invalid := func(reason string) {
			fail("INVALID_DNS_GROUP", "steer", v.Main.ID, "dns_groups", "DNS 解析组 "+g.Profile+" / "+g.Route+"："+reason)
		}
		key := [2]string{g.Profile, g.Route}
		if seen[key] {
			invalid("同一条解析路径只能设置一次")
		}
		seen[key] = true
		if !paths[key] || !profiles[g.Profile].Enabled || !routes[g.Route].Enabled || routes[g.Route].Kind == "block" {
			invalid("关联路径已失效，请在 DNS 分流图移除本地设置")
		}
		if !oneOf(g.Strategy, "manual", "fallback", "race") || len(g.Members) < 1 || len(g.Members) > 8 || (g.Strategy != "manual" && len(g.Members) < 2) {
			invalid("请选择有效策略和 1 至 8 个上游，自动策略至少需要两个")
		}
		for i, id := range g.Members {
			if !profiles[id].Enabled || slices.Contains(g.Members[:i], id) {
				invalid("上游不存在、已停用或重复")
			}
		}
		exit := routes[g.Outbound()]
		if !exit.Enabled || !oneOf(exit.Kind, "direct", "single", "wireguard", "selector") {
			invalid("查询出口不可用")
		}
		if g.Node != "" && (g.Exit == "" || exit.Kind != "single" || !slices.Contains(exit.PrimaryNodes(), g.Node)) {
			invalid("指定节点不在所选出口内")
		}
		if !oneOf(g.Cache, "", "off", "fresh") || !oneOf(g.Family, "", "ipv4", "ipv6") || g.TTL < 0 || g.TTL > 86400 || g.TimeoutMS < 0 || g.TimeoutMS > 30000 || (g.TimeoutMS > 0 && g.TimeoutMS < 100) {
			invalid("检查缓存、地址族、TTL 或超时设置")
		}
	}
}
