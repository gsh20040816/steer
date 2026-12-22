// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"slices"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestMissingDNSDetourUsesPlatformDefault(t *testing.T) {
	sample := strings.Replace(samplePolicyConfigJSON(), `"server": "202.120.190.208", "detour": "direct"`, `"server": "202.120.190.208"`, 1)
	for _, tc := range []struct {
		follow bool
		want   string
	}{{false, "direct"}, {true, ""}} {
		cfg := basePolicyTestIntent("https://sub.example/policy.json")
		result, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], sample, nil, UpdateOptions{AllowWireGuard: true, FollowBusinessDNS: tc.follow})
		if err != nil {
			t.Fatal(err)
		}
		found := false
		for _, profile := range result.Candidate.DNSProfiles {
			if profile.Server == "202.120.190.208" {
				found = true
				if profile.QueryRoute != tc.want {
					t.Fatalf("follow=%t: got %q, want %q", tc.follow, profile.QueryRoute, tc.want)
				}
			}
		}
		if !found {
			t.Fatal("missing DNS server")
		}
	}
}

func TestPolicyKeepsDirectWireGuardSelector(t *testing.T) {
	for _, first := range []string{"direct", "wg-101", "not-a-member"} {
		t.Run(first, func(t *testing.T) {
			sample := strings.Replace(samplePolicyConfigJSON(), `"outbounds": [`, `"outbounds": [
    {"type":"selector","tag":"校园网","outbounds":["direct","wg-101"],"default":"`+first+`"},`, 1)
			sample = strings.Replace(sample, `"server": "202.120.190.208", "detour": "direct"`, `"server": "202.120.190.208", "detour": "校园网"`, 1)
			sample = strings.Replace(sample, `{"action": "sniff"}`, `{"action":"sniff"},
    {"domain":["campus.bovmelo.top"],"outbound":"校园网"},
    {"ip_cidr":["10.8.0.4/32"],"outbound":"校园网"}`, 1)
			cfg := basePolicyTestIntent("https://sub.example/nekobox-full.json")
			last := ""
			for i := 0; i < 2; i++ {
				result, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], sample, SubscriptionNodes(cfg, cfg.Subscriptions[0].ID), UpdateOptions{AllowWireGuard: true})
				if first == "not-a-member" {
					if err == nil {
						t.Fatal("invalid selector default accepted")
					}
					return
				}
				if err != nil {
					t.Fatal(err)
				}
				cfg = result.Candidate
				var selector model.Route
				var wg, dns string
				for _, r := range cfg.Routes {
					if r.Kind == "wireguard" {
						wg = r.ID
					}
					if r.Kind == "selector" {
						selector = r
					}
				}
				for _, p := range cfg.DNSProfiles {
					if p.Server == "202.120.190.208" {
						dns = p.ID
						if p.QueryRoute != selector.ID && selector.ID != "" {
							t.Fatalf("campus DNS lost its explicit selector query route: %+v", p)
						}
					}
				}
				want := []string{"direct", wg}
				if first == "wg-101" {
					slices.Reverse(want)
				}
				if wg == "" || selector.ID == "" || selector.Name != "校园网" || selector.SourceSubscription != "submelo" || !selector.Enabled || !slices.Equal(selector.Members, want) || (i > 0 && last != selector.ID) {
					t.Fatalf("selector not preserved: %+v", selector)
				}
				last = selector.ID
				n := 0
				for _, r := range cfg.Rules {
					if r.Route == selector.ID {
						n++
						if len(r.DomainMatch) > 0 && (dns == "" || r.DNSProfile != dns) {
							t.Fatalf("missing selector DNS: %v", r)
						}
					}
				}
				if n != 2 {
					t.Fatalf("expected domain and IP rules for selector, got %d", n)
				}
			}
		})
	}
}

func TestPolicyPreservesIndependentRouteSelectors(t *testing.T) {
	sample := strings.Replace(samplePolicyConfigJSON(), `"outbounds": [`, `"outbounds": [
    {"type":"selector","tag":"Office","outbounds":["direct","wg-101","Proxy","us-node"],"default":"Proxy"},
    {"type":"selector","tag":"Media","outbounds":["direct","jp-node"]},`, 1)
	sample = strings.Replace(sample, `{"action": "sniff"}`, `{"action":"sniff"},
    {"domain":["office.example"],"outbound":"Office"},
    {"domain":["media.example"],"outbound":"Media"}`, 1)
	cfg := basePolicyTestIntent("https://sub.example/nekobox-full.json")
	var last map[string]model.Route
	for pass := 0; pass < 2; pass++ {
		synced, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], sample, SubscriptionNodes(cfg, cfg.Subscriptions[0].ID), UpdateOptions{AllowWireGuard: true})
		if err != nil {
			t.Fatal(err)
		}
		cfg = synced.Candidate
		routes := map[string]model.Route{}
		for _, route := range cfg.Routes {
			routes[route.Name] = route
		}
		if proxy := routes["Proxy"]; proxy.Kind != "single" || len(proxy.Nodes) != 2 {
			t.Fatalf("proxy-only node pool changed: %+v", proxy)
		}
		for name, want := range map[string][]string{
			"Office": {routes["Proxy"].ID, "direct", routes["wg-101"].ID, routes["us-node"].ID},
			"Media":  {"direct", routes["jp-node"].ID},
		} {
			got := routes[name]
			if got.Kind != "selector" || got.ID == "" || !slices.Equal(got.Members, want) ||
				(last != nil && (last[name].ID != got.ID || !slices.Equal(last[name].Members, got.Members))) {
				t.Fatalf("selector %q: want stable members %v, got %+v", name, want, got)
			}
			if !slices.ContainsFunc(cfg.Rules, func(r model.Rule) bool {
				return r.Route == got.ID && slices.Contains(r.DomainMatch, "full:"+strings.ToLower(name)+".example")
			}) {
				t.Fatalf("rule not bound to %s", name)
			}
		}
		last = routes
	}
}

func TestPolicyRejectsUnresolvedRouteSelector(t *testing.T) {
	for _, invalid := range []string{"direct", "DIRECT", "Office", "missing"} {
		t.Run(invalid, func(t *testing.T) {
			sample := strings.Replace(samplePolicyConfigJSON(), `"outbounds": [`, `"outbounds": [
    {"type":"selector","tag":"Office","outbounds":["direct","wg-101","us-node","`+invalid+`"]},`, 1)
			cfg := basePolicyTestIntent("https://sub.example/nekobox-full.json")
			_, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], sample, nil, UpdateOptions{AllowWireGuard: true})
			if err == nil || !strings.Contains(err.Error(), "selector") {
				t.Fatalf("invalid selector accepted: %v", err)
			}
		})
	}
}

func TestPolicyLegacyPlatformKeepsMixedDefault(t *testing.T) {
	sample := strings.Replace(samplePolicyConfigJSON(), `"outbounds": [`, `"outbounds": [
    {"type":"selector","tag":"Office","outbounds":["direct","us-node"]},`, 1)
	sample = strings.Replace(sample, `"final": "Proxy"`, `"final": "Office"`, 1)
	cfg := basePolicyTestIntent("https://sub.example/nekobox-full.json")
	synced, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], sample, nil, UpdateOptions{})
	if err != nil {
		t.Fatal(err)
	}
	for _, route := range synced.Candidate.Routes {
		if route.Kind == "selector" {
			t.Fatal("legacy adapter cannot persist selector members")
		}
	}
	for _, rule := range synced.Candidate.Rules {
		if rule.Default && rule.Route != "direct" {
			t.Fatalf("mixed default unexpectedly changed: %q", rule.Route)
		}
	}
}

func policyFixtureWithDisabledBackup(t *testing.T) (model.Intent, UpdateOptions, []model.Node) {
	t.Helper()
	cfg := basePolicyTestIntent("https://sub.example/nekobox-full.json")
	opts := UpdateOptions{AllowWireGuard: true}
	base, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], samplePolicyConfigJSON(), nil, opts)
	if err != nil {
		t.Fatal(err)
	}
	nodes := base.MergedNodes
	for i := range nodes {
		if nodes[i].Name == "us-node" {
			nodes[i].Enabled = false
		}
	}
	return cfg, opts, nodes
}

func TestPolicyRouteSelectorRetainsUsableDefault(t *testing.T) {
	cfg, opts, nodes := policyFixtureWithDisabledBackup(t)
	for _, tc := range []struct {
		name, groups, want string
	}{
		{"disabled backup", `{"type":"selector","tag":"Office","outbounds":["direct","wg-101","us-node"],"default":"wg-101"},`, "wg-101"},
		{"disabled backup group", `{"type":"selector","tag":"Office","outbounds":["direct","jp-node","us-group"],"default":"jp-node"},`, "jp-node"},
		{"nested selected", `{"type":"selector","tag":"Office","outbounds":["direct","Inner"],"default":"Inner"},
			{"type":"selector","tag":"Inner","outbounds":["direct","wg-101"],"default":"wg-101"},`, "wg-101"},
		{"nested backup", `{"type":"selector","tag":"Inner","outbounds":["direct","jp-node"]},
			{"type":"selector","tag":"Office","outbounds":["wg-101","Inner"]},`, "wg-101"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			raw := strings.Replace(samplePolicyConfigJSON(), `"outbounds": [`, `"outbounds": [`+tc.groups, 1)
			raw = strings.Replace(raw, `"final": "Proxy"`, `"final": "Office"`, 1)
			synced, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], raw, nodes, opts)
			if err != nil {
				t.Fatal(err)
			}
			if v := model.Validate(synced.Candidate); !v.OK {
				t.Fatal(v.Errors)
			}
			var finalID string
			for _, rule := range synced.Candidate.Rules {
				if rule.Default {
					finalID = rule.Route
				}
			}
			if !slices.ContainsFunc(synced.Candidate.Routes, func(r model.Route) bool {
				return r.ID == finalID && r.Name == tc.want && r.Enabled
			}) {
				t.Fatalf("wanted default %s, got route %s", tc.want, finalID)
			}
			if !slices.ContainsFunc(synced.ParseResult.SkippedReasons, func(r SkippedReason) bool {
				return r.Code == "SELECTOR_DEFAULT_ONLY" && strings.Contains(r.Detail, "Office") && strings.Contains(r.Detail, tc.want)
			}) {
				t.Fatalf("missing fallback warning: %+v", synced.ParseResult.SkippedReasons)
			}
		})
	}
}

func TestPolicyRouteSelectorFallbackRequiresValidGraph(t *testing.T) {
	cfg, opts, nodes := policyFixtureWithDisabledBackup(t)
	for name, groups := range map[string]string{
		"disabled default": `{"type":"selector","tag":"Office","outbounds":["us-node","direct"]},`,
		"missing":          `{"type":"selector","tag":"Office","outbounds":["direct","us-node","missing"]},`,
		"bad default":      `{"type":"selector","tag":"Office","outbounds":["direct","us-node"],"default":"wg-101"},`,
		"repeated alias":   `{"type":"selector","tag":"Office","outbounds":["direct","us-node","DIRECT"]},`,
		"repeated backup":  `{"type":"selector","tag":"Office","outbounds":["direct","us-node","us-node"]},`,
		"self":             `{"type":"selector","tag":"Office","outbounds":["direct","us-node","Office"]},`,
		"cycle": `{"type":"selector","tag":"Office","outbounds":["direct","Inner"]},
			{"type":"selector","tag":"Inner","outbounds":["wg-101","Office"]},`,
		"hidden cycle": `{"type":"selector","tag":"Office","outbounds":["direct","Pool","us-node"]},
			{"type":"selector","tag":"Pool","outbounds":["jp-node","Office"]},`,
		"detour cycle": `{"type":"selector","tag":"Office","outbounds":["direct","hop","us-node"]},
			{"type":"socks","tag":"hop","server":"192.0.2.2","server_port":1080,"detour":"Office"},`,
		"unknown nested backup": `{"type":"selector","tag":"Office","outbounds":["direct","Inner"]},
			{"type":"selector","tag":"Inner","outbounds":["wg-101","unknown"]},`,
	} {
		t.Run(name, func(t *testing.T) {
			raw := strings.Replace(samplePolicyConfigJSON(), `"outbounds": [`, `"outbounds": [`+groups, 1)
			if _, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], raw, nodes, opts); err == nil || !strings.Contains(err.Error(), "selector") {
				t.Fatalf("unsafe selector fallback accepted: %v", err)
			}
		})
	}
}
