// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestCompileCustomRemoteRuleSetsAndUnderlay(t *testing.T) {
	intent := representativeIntent()
	dnsID := intent.DNSProfiles[0].ID
	intent.RuleSets = []model.RuleSet{
		{
			ID:             "direct_ads",
			Enabled:        true,
			Name:           "Direct Ads SRS",
			Format:         "binary",
			URL:            "https://rules.direct.example/ads.srs",
			UpdateInterval: "12h",
		},
		{
			ID:      "proxy_ai",
			Enabled: true,
			Name:    "AI Source JSON",
			Format:  "source",
			URL:     "https://raw.githubusercontent.com/example/rules/ai.json",
			Detour:  "proxy",
		},
		{
			ID:      "unused_rs",
			Enabled: true,
			Name:    "Unused",
			Format:  "binary",
			URL:     "https://unused.example/rules.srs",
		},
	}
	intent.Rules = []model.Rule{
		{
			ID:         "block_ads",
			Enabled:    true,
			Name:       "Block Ads",
			Route:      "block",
			DNSProfile: dnsID,
			RuleSet:    []string{"direct_ads"},
		},
		{
			ID:         "route_ai",
			Enabled:    true,
			Name:       "AI via Proxy",
			Route:      "proxy",
			DNSProfile: dnsID,
			RuleSet:    []string{"proxy_ai"},
		},
		{
			ID:         "default_rule",
			Enabled:    true,
			Default:    true,
			Route:      "direct",
			DNSProfile: dnsID,
		},
	}

	val := model.Validate(intent)
	if !val.OK {
		t.Fatalf("expected valid intent with rule_sets, got errors: %#v", val.Errors)
	}

	out := Compile(intent, testOptions())
	if !slices.Contains(out.Underlay.Domains, "rules.direct.example") {
		t.Fatalf("direct-detour rule_set domain missing from underlay: %#v", out.Underlay.Domains)
	}
	if slices.Contains(out.Underlay.Domains, "raw.githubusercontent.com") {
		t.Fatalf("proxy-detour rule_set domain must not bypass via underlay: %#v", out.Underlay.Domains)
	}

	encoded, err := json.Marshal(out.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	raw := string(encoded)
	for _, mustContain := range []string{
		`"tag":"steer-ruleset-direct_ads"`,
		`"format":"binary"`,
		`"update_interval":"12h"`,
		`"http_clients":[{"tag":"steer-geodata"}]`,
		`"default_http_client":"steer-geodata"`,
		`"tag":"steer-ruleset-proxy_ai"`,
		`"format":"source"`,
		`"update_interval":"24h"`,
		`"http_client":{"detour":"steer-route-proxy"}`,
		`"rule_set":["steer-ruleset-direct_ads"]`,
		`"rule_set":["steer-ruleset-proxy_ai"]`,
		`"cache_file":{"cache_id":"steer","enabled":true`,
	} {
		if !strings.Contains(raw, mustContain) {
			t.Fatalf("compiled sing-box config missing %s:\n%s", mustContain, raw)
		}
	}
	if strings.Contains(raw, `"detour":"steer-route-direct"`) {
		t.Fatalf("direct rule_set must use direct default_http_client rather than detouring to an empty direct outbound:\n%s", raw)
	}
	if strings.Contains(raw, "unused_rs") {
		t.Fatalf("unreferenced rule_set should not be compiled into sing-box:\n%s", raw)
	}
	if strings.Contains(raw, "download_detour") {
		t.Fatalf("compiled sing-box config must use http_client.detour instead of deprecated download_detour:\n%s", raw)
	}
}

func TestCompileAutoSelectedMultiNodeRouteDefaultsToURLTestOutbound(t *testing.T) {
	intent := representativeIntent()
	intent.Nodes = append(intent.Nodes, model.Node{
		ID: "node_b", Enabled: true, Name: "Backup", Type: "socks", Server: "198.51.100.20", ServerPort: 1080,
	})
	for i := range intent.Routes {
		if intent.Routes[i].ID == "proxy" {
			intent.Routes[i].Nodes = []string{intent.Routes[i].Node, "node_b"}
			intent.Routes[i].Node = ""
			intent.Routes[i].Selection = "auto"
		}
	}
	if val := model.Validate(intent); !val.OK {
		t.Fatalf("expected auto-selection route to validate: %#v", val.Errors)
	}
	out := Compile(intent, testOptions())
	encoded, err := json.Marshal(out.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(encoded), `"tag":"steer-route-proxy"`) ||
		!strings.Contains(string(encoded), `"default":"steer-route-proxy-auto"`) {
		t.Fatalf("expected selector default to point to urltest auto outbound:\n%s", encoded)
	}
}
