// SPDX-License-Identifier: GPL-3.0-or-later

package openwrt

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
)

func TestPlanOwnsOpenWrtResourcesAndCompilerTarget(t *testing.T) {
	value := model.Intent{
		LocalProxies: []model.LocalProxy{{Enabled: true, ListenPort: 20000}},
		Rules:        []model.Rule{{Enabled: true, SourceMACAddress: []string{"02:00:00:00:00:10"}}},
	}
	plan := NewPlan(value)
	target := plan.CompilerTarget()
	encoded, _ := json.Marshal(target)
	if len(target.Inbounds) != 2 || !strings.Contains(string(encoded), `"auto_redirect":true`) {
		t.Fatalf("compiler target omitted OpenWrt native inbounds: %s", encoded)
	}
	tun := target.Inbounds[0].(map[string]any)
	if tun["dns_mode"] != "hijack" {
		t.Fatalf("OpenWrt TUN must enable native DNS hijacking: %#v", tun)
	}
}

func TestOpenWrtCompilerTargetUsesSharedLocalProxyResolve(t *testing.T) {
	value, err := Decode(strings.NewReader(minimalConfig))
	if err != nil {
		t.Fatal(err)
	}
	value.LocalProxies = []model.LocalProxy{{ID: "local", Enabled: true, Protocol: "http", Listen: "127.0.0.1", ListenPort: 1090}}
	value.Rules = append([]model.Rule{{ID: "local", Enabled: true, DNSProfile: "direct_dns", Route: "direct", Inbound: []string{"local"}}}, value.Rules...)
	bundle := compiler.Compile(value, compiler.Options{Target: NewPlan(value).CompilerTarget()})
	rules := bundle.SingBox["route"].(map[string]any)["rules"].([]any)
	if len(rules) < 2 || !reflect.DeepEqual(rules[1], map[string]any{
		"action": "hijack-dns", "inbound": []string{"steer-tun"}, "network": []string{"tcp", "udp"}, "port": []uint16{53},
	}) {
		t.Fatalf("TUN DNS fallback must precede sniff and bypass: %#v", rules)
	}
	if len(rules) < 6 || rules[0].(map[string]any)["action"] != "hijack-dns" ||
		rules[2].(map[string]any)["action"] != "route" || !reflect.DeepEqual(rules[2].(map[string]any)["network"], []string{"icmp"}) ||
		rules[2].(map[string]any)["outbound"] != "steer-route-direct" ||
		rules[3].(map[string]any)["action"] != "sniff" || rules[4].(map[string]any)["action"] != "resolve" ||
		!reflect.DeepEqual(rules[4].(map[string]any)["inbound"], []string{"steer-tun", "steer-local-local"}) ||
		rules[5].(map[string]any)["outbound"] != "steer-route-direct" {
		t.Fatalf("OpenWrt target lost shared ICMP/sniff/resolve/route semantics: %#v", rules)
	}
}

func TestOpenWrtDNSFollowsBusinessRouteByDefault(t *testing.T) {
	value, err := Decode(strings.NewReader(minimalConfig))
	if err != nil {
		t.Fatal(err)
	}
	value.Nodes = append(value.Nodes, model.Node{ID: "n1", Enabled: true, Type: "socks", Server: "192.0.2.10", ServerPort: 1080})
	value.Routes = append(value.Routes, model.Route{ID: "via_proxy", Enabled: true, Kind: "single", Nodes: []string{"n1"}})
	value.Rules = []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: value.DNSProfiles[0].ID, Route: "via_proxy"}}
	for _, target := range []compiler.Target{NewPlan(value).CompilerTarget()} {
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
