// SPDX-License-Identifier: GPL-3.0-or-later

package uistate

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
)

func fixtureIntent() model.Intent {
	return model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://www.baidu.com/", ProbeProxyURL: "https://www.google.com/generate_204",
			SpeedtestProxyURL: "https://speed.cloudflare.com/__down?bytes=1000000",
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes: []model.Node{
			{ID: "n1", Enabled: true, Name: "HK-01", Type: "vless", Server: "hk.example", ServerPort: 443, NodeCredentials: model.NodeCredentials{UUID: "secret-uuid-1"}},
			{ID: "n2", Enabled: true, Name: "JP-01", Type: "vless", Server: "jp.example", ServerPort: 443, NodeCredentials: model.NodeCredentials{UUID: "secret-uuid-2"}},
		},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Name: "Direct", Kind: "direct"},
			{ID: "proxy", Enabled: true, Name: "Proxy", Kind: "single", Nodes: []string{"n1"}},
		},
		DNSProfiles: []model.DNSProfile{
			{ID: "dns1", Enabled: true, Name: "Default DNS", Protocol: "https", Server: "1.1.1.1", ServerPort: 443},
		},
		Rules: []model.Rule{
			{ID: "r1", Enabled: true, Name: "Rule 1", DNSProfile: "dns1", Route: "proxy", DomainMatch: []string{"domain:example.com"}},
			{ID: "default", Enabled: true, Default: true, Name: "Default", DNSProfile: "dns1", Route: "direct"},
		},
	}
}

func TestBuildDiffIdenticalAndMetadataOnly(t *testing.T) {
	opts := compiler.Options{StateDirectory: "/var/lib/steer"}
	active := fixtureIntent()
	same := BuildDiff(&active, active, opts)
	if !same.HasActive || same.HasChanges || same.WillRestart || same.HotSwitchOnly || len(same.Changes) != 0 {
		t.Fatalf("expected empty diff for identical intent, got %+v", same)
	}

	// Renaming an unreferenced node or changing ProbeDirectURL leaves compiled sing-box unchanged.
	meta := fixtureIntent()
	meta.Nodes[1].Name = "JP-Renamed"
	meta.Main.ProbeDirectURL = "https://www.qq.com/"
	diff := BuildDiff(&active, meta, opts)
	if !diff.HasChanges || diff.WillRestart || !diff.HotSwitchOnly {
		t.Fatalf("expected metadata-only hot switch diff, got %+v", diff)
	}
}

func TestBuildDiffMasksSecretsAndDetectsReorderAndRoutePool(t *testing.T) {
	opts := compiler.Options{StateDirectory: "/var/lib/steer"}
	active := fixtureIntent()
	cand := fixtureIntent()
	cand.Nodes[0].UUID = "top-secret-new-uuid"
	cand.Routes[1].Nodes = []string{"n1", "n2"}
	cand.Rules = append([]model.Rule{
		{ID: "r2", Enabled: true, Name: "Rule 2", DNSProfile: "dns1", Route: "direct", DomainMatch: []string{"domain:cn.example"}},
	}, cand.Rules...)
	// Swap order of r1 and default? No, keep default last and test reorder with two ordinary rules.
	active.Rules = []model.Rule{
		{ID: "r1", Enabled: true, Name: "Rule 1", DNSProfile: "dns1", Route: "proxy", DomainMatch: []string{"domain:example.com"}},
		{ID: "r2", Enabled: true, Name: "Rule 2", DNSProfile: "dns1", Route: "direct", DomainMatch: []string{"domain:cn.example"}},
		{ID: "default", Enabled: true, Default: true, Name: "Default", DNSProfile: "dns1", Route: "direct"},
	}
	cand.Rules = []model.Rule{
		{ID: "r2", Enabled: true, Name: "Rule 2", DNSProfile: "dns1", Route: "direct", DomainMatch: []string{"domain:cn.example"}},
		{ID: "r1", Enabled: true, Name: "Rule 1", DNSProfile: "dns1", Route: "proxy", DomainMatch: []string{"domain:example.com"}},
		{ID: "default", Enabled: true, Default: true, Name: "Default", DNSProfile: "dns1", Route: "direct"},
	}

	diff := BuildDiff(&active, cand, opts)
	if !diff.HasChanges || !diff.WillRestart || diff.HotSwitchOnly {
		t.Fatalf("expected restart diff, got %+v", diff)
	}
	raw, _ := json.Marshal(diff)
	text := string(raw)
	if strings.Contains(text, "top-secret-new-uuid") || strings.Contains(text, "secret-uuid-1") {
		t.Fatalf("diff leaked node credentials: %s", text)
	}
	if !strings.Contains(text, `"section":"routes"`) || !strings.Contains(text, `"nodes"`) {
		t.Fatalf("expected route nodes change in diff: %s", text)
	}
	if !strings.Contains(text, `"action":"reordered"`) {
		t.Fatalf("expected rule reorder change in diff: %s", text)
	}
}

func TestBuildDiffColdStart(t *testing.T) {
	opts := compiler.Options{StateDirectory: "/var/lib/steer"}
	cand := fixtureIntent()
	diff := BuildDiff(nil, cand, opts)
	if diff.HasActive || !diff.HasChanges || !diff.WillRestart {
		t.Fatalf("expected cold-start restart diff, got %+v", diff)
	}
	cand.Main.Enabled = false
	stopped := BuildDiff(nil, cand, opts)
	if stopped.HasChanges || stopped.WillRestart {
		t.Fatalf("disabled candidate with no active generation should have no changes: %+v", stopped)
	}
}

func TestBuildDiffTreatsNilAndEmptySlicesAsEqual(t *testing.T) {
	opts := compiler.Options{StateDirectory: "/var/lib/steer"}
	active := fixtureIntent()
	cand := fixtureIntent()
	cand.Main.InfraDomains = []string{}
	cand.Main.Bypass.Interfaces = []string{}
	cand.Main.Bypass.SourceCIDRs = []string{}
	cand.Main.Bypass.Ports = []int{}
	cand.Rules[0].Inbound = []string{}
	cand.Rules[0].IPMatch = []string{}
	cand.Rules[0].Port = []int{}
	cand.Rules[0].PortRange = []string{}
	cand.Nodes[0].ALPN = []string{}
	cand.Nodes[0].ExtraArgs = []string{}

	diff := BuildDiff(&active, cand, opts)
	if diff.HasChanges || diff.WillRestart || diff.HotSwitchOnly || len(diff.Changes) != 0 {
		t.Fatalf("nil vs empty slices must not produce diff changes: %+v", diff)
	}
}
