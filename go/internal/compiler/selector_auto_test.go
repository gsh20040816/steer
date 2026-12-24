// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"slices"
	"testing"

	model "github.com/steer-org/steer/go/internal/intent"
)

func TestCompileSelectorWithSmartSwitch(t *testing.T) {
	v := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{{
				Route:       "home",
				Mode:        "rules",
				DefaultAuto: true,
				Fallback:    "proxy",
				Rules: []model.SelectorAutoRule{{
					Name:   "Home DNS",
					Target: "direct",
					Probes: []model.SelectorAutoProbe{{Kind: "dns", Server: "192.168.1.1", Domain: "router.home.arpa"}},
				}},
			}},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes:     []model.Node{{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080}},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single", Node: "n1"},
			{ID: "home", Enabled: true, Kind: "selector", Members: []string{"direct", "proxy"}},
		},
		DNSProfiles: []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "home"}},
	}

	out := Compile(v, Options{StateDirectory: t.TempDir()})
	outbounds := out.SingBox["outbounds"].([]any)
	byTag := map[string]map[string]any{}
	for _, raw := range outbounds {
		m := raw.(map[string]any)
		byTag[m["tag"].(string)] = m
	}

	inner, ok := byTag["steer-route-home-smart"]
	if !ok {
		t.Fatalf("missing inner selector steer-route-home-smart: %#v", byTag)
	}
	if inner["type"] != "selector" || inner["default"] != "steer-route-proxy" {
		t.Fatalf("unexpected inner selector: %#v", inner)
	}
	if !slices.Equal(inner["outbounds"].([]string), []string{"steer-route-direct", "steer-route-proxy"}) {
		t.Fatalf("unexpected inner members: %#v", inner["outbounds"])
	}

	outer, ok := byTag["steer-route-home"]
	if !ok {
		t.Fatalf("missing outer selector steer-route-home")
	}
	if outer["default"] != "steer-route-home-smart" {
		t.Fatalf("expected default_auto to select steer-route-home-smart, got %#v", outer["default"])
	}
	if !slices.Equal(outer["outbounds"].([]string), []string{"steer-route-direct", "steer-route-proxy", "steer-route-home-smart"}) {
		t.Fatalf("unexpected outer members: %#v", outer["outbounds"])
	}

	// Changing a probe parameter must change RuntimeDigest even when sing-box.json is identical.
	v2 := v
	v2.Main.SelectorAutos = []model.SelectorAuto{v.Main.SelectorAutos[0]}
	v2.Main.SelectorAutos[0].Rules = []model.SelectorAutoRule{{
		Name:   "Home DNS",
		Target: "direct",
		Probes: []model.SelectorAutoProbe{{Kind: "dns", Server: "10.0.0.1", Domain: "router.home.arpa"}},
	}}
	out2 := Compile(v2, Options{StateDirectory: t.TempDir()})
	if out.RuntimeDigest == out2.RuntimeDigest {
		t.Fatal("RuntimeDigest must change when selector_autos probe changes")
	}
}

func TestCompileMultiNodePoolWithSmartSwitch(t *testing.T) {
	v := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{
				{
					Route:       "proxy",
					Mode:        "script",
					DefaultAuto: true,
					Fallback:    model.SelectorAutoURLTestTarget,
					Script:      "def select(ctx):\n  return \"n1\"\n",
				},
				{
					Route:    "proxy",
					UDP:      true,
					Mode:     "script",
					Fallback: "n2",
					Script:   "def select(ctx):\n  return \"@auto\"\n",
				},
			},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes: []model.Node{
			{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080},
			{ID: "n2", Enabled: true, Type: "socks", Server: "198.51.100.2", ServerPort: 1080},
		},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single", Nodes: []string{"n1", "n2"}, UDPNodes: []string{"n1", "n2"}},
		},
		DNSProfiles: []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "proxy"}},
	}

	out := Compile(v, Options{StateDirectory: t.TempDir()})
	byTag := map[string]map[string]any{}
	for _, raw := range out.SingBox["outbounds"].([]any) {
		m := raw.(map[string]any)
		byTag[m["tag"].(string)] = m
	}

	// Primary pool keeps urltest (-auto) AND adds smart selector (-smart).
	smart, ok := byTag["steer-route-proxy-smart"]
	if !ok {
		t.Fatalf("missing primary smart selector steer-route-proxy-smart")
	}
	if smart["type"] != "selector" || smart["default"] != "steer-route-proxy-auto" {
		t.Fatalf("unexpected primary smart selector: %#v", smart)
	}
	wantSmart := []string{"steer-route-proxy-node-n1", "steer-route-proxy-node-n2", "steer-route-proxy-auto"}
	if !slices.Equal(smart["outbounds"].([]string), wantSmart) {
		t.Fatalf("unexpected primary smart members: %#v", smart["outbounds"])
	}
	outer := byTag["steer-route-proxy"]
	if outer["default"] != "steer-route-proxy-smart" {
		t.Fatalf("expected default_auto to select steer-route-proxy-smart, got %#v", outer["default"])
	}
	wantOuter := append(append([]string{}, wantSmart...), "steer-route-proxy-smart")
	if !slices.Equal(outer["outbounds"].([]string), wantOuter) {
		t.Fatalf("unexpected primary outer members: %#v", outer["outbounds"])
	}

	// UDP pool keeps urltest (-udp-auto) AND adds smart selector (-udp-smart).
	udpSmart, ok := byTag["steer-route-proxy-udp-smart"]
	if !ok {
		t.Fatalf("missing UDP smart selector steer-route-proxy-udp-smart")
	}
	if udpSmart["default"] != "steer-route-proxy-udp-node-n2" {
		t.Fatalf("unexpected UDP smart default: %#v", udpSmart["default"])
	}
	udpOuter := byTag["steer-route-proxy-udp"]
	if udpOuter["default"] != "steer-route-proxy-udp-node-n1" {
		t.Fatalf("expected UDP default_auto=false to keep first node default, got %#v", udpOuter["default"])
	}

	// Multiple named policies on the same primary pool emit separate inner selectors.
	v.Main.SelectorAutos = []model.SelectorAuto{
		{ID: "campus", Name: "校园网", Route: "proxy", Mode: "script", DefaultAuto: false, Fallback: "n1", Script: "def select(ctx):\n  return \"n1\"\n"},
		{ID: "home", Name: "家庭网", Route: "proxy", Mode: "script", DefaultAuto: true, Fallback: model.SelectorAutoURLTestTarget, Script: "def select(ctx):\n  return \"@auto\"\n"},
	}
	outMulti := Compile(v, Options{StateDirectory: t.TempDir()})
	byTagMulti := map[string]map[string]any{}
	for _, raw := range outMulti.SingBox["outbounds"].([]any) {
		m := raw.(map[string]any)
		byTagMulti[m["tag"].(string)] = m
	}
	if _, ok := byTagMulti["steer-route-proxy-smart-campus"]; !ok {
		t.Fatal("missing steer-route-proxy-smart-campus")
	}
	if _, ok := byTagMulti["steer-route-proxy-smart-home"]; !ok {
		t.Fatal("missing steer-route-proxy-smart-home")
	}
	outerMulti := byTagMulti["steer-route-proxy"]
	if outerMulti["default"] != "steer-route-proxy-smart-home" {
		t.Fatalf("expected default policy steer-route-proxy-smart-home, got %#v", outerMulti["default"])
	}
	wantMultiOuter := []string{
		"steer-route-proxy-node-n1",
		"steer-route-proxy-node-n2",
		"steer-route-proxy-auto",
		"steer-route-proxy-smart-campus",
		"steer-route-proxy-smart-home",
	}
	if !slices.Equal(outerMulti["outbounds"].([]string), wantMultiOuter) {
		t.Fatalf("unexpected multi-policy outer outbounds: %#v", outerMulti["outbounds"])
	}
}
