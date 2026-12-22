// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"

	model "github.com/steer-org/steer/go/internal/intent"
)

func testWGKey(seed byte) string {
	buf := make([]byte, 32)
	for i := range buf {
		buf[i] = seed + byte(i)
	}
	return base64.StdEncoding.EncodeToString(buf)
}

func samplePolicyConfigJSON() string {
	priv := testWGKey(1)
	pub := testWGKey(33)
	return `{
  "log": {"level": "info"},
  "dns": {
    "servers": [
      {"tag": "dns-hosts", "type": "hosts", "predefined": {"sub.campus.test": "10.8.0.3"}},
      {"tag": "dns-remote", "type": "https", "server": "1.1.1.1", "server_port": 443, "detour": "Proxy"},
      {"tag": "dns-domestic", "type": "https", "server": "223.5.5.5", "server_port": 443, "detour": "direct"},
      {"tag": "dns-campus", "type": "udp", "server": "202.120.190.208", "detour": "direct"}
    ],
    "rules": [
      {"domain_suffix": ["campus.test"], "server": "dns-campus"},
      {"domain": ["sub.campus.test"], "server": "dns-hosts"},
      {"rule_set": ["geosite:cn"], "server": "dns-domestic"}
    ],
    "final": "dns-remote"
  },
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wg-101",
      "address": ["10.8.0.101/32"],
      "mtu": 1420,
      "private_key": "` + priv + `",
      "peers": [
        {
          "address": "106.14.163.150",
          "port": 51820,
          "public_key": "` + pub + `",
          "allowed_ips": ["10.8.0.0/24", "10.200.64.0/22"],
          "persistent_keepalive_interval": 25
        }
      ]
    }
  ],
  "outbounds": [
    {"type": "selector", "tag": "Proxy", "outbounds": ["us-group", "jp-group"], "default": "jp-group"},
    {"type": "selector", "tag": "us-group", "outbounds": ["us-node"]},
    {"type": "selector", "tag": "jp-group", "outbounds": ["jp-node"]},
    {
      "type": "vless",
      "tag": "us-node",
      "server": "us.example.com",
      "server_port": 443,
      "uuid": "00000000-0000-4000-8000-000000000001",
      "tls": {"enabled": true, "server_name": "us.example.com"}
    },
    {
      "type": "trojan",
      "tag": "jp-node",
      "server": "jp.example.com",
      "server_port": 443,
      "password": "secret-password",
      "tls": {"enabled": true, "server_name": "jp.example.com"}
    },
    {"type": "direct", "tag": "direct"},
    {"type": "block", "tag": "reject"}
  ],
  "route": {
    "rule_set": [
      {"type": "local", "tag": "geosite:cn", "path": "geosite:cn"},
      {
        "type": "remote",
        "tag": "ai-rules",
        "format": "source",
        "url": "https://rules.example.com/ai.json",
        "download_detour": "Proxy",
        "update_interval": "1d"
      }
    ],
    "rules": [
      {"action": "sniff"},
      {"protocol": "dns", "action": "hijack-dns"},
      {"domain": ["n305.campus.test"], "outbound": "direct"},
      {"domain_suffix": ["n305.campus.test"], "outbound": "direct"},
      {"domain": ["sub.campus.test"], "outbound": "direct"},
      {"ip_cidr": ["10.8.0.0/24"], "outbound": "wg-101"},
      {"ip_cidr": ["10.200.64.0/22"], "outbound": "wg-101"},
      {"rule_set": ["ai-rules"], "outbound": "Proxy"},
      {"rule_set": ["geosite:cn"], "outbound": "direct"}
    ],
    "final": "Proxy"
  }
}`
}

func basePolicyTestIntent(subURL string) model.Intent {
	return model.Intent{
		Main: model.Main{
			ID:                "main",
			SchemaVersion:     model.SchemaVersion,
			Enabled:           true,
			LogLevel:          "warn",
			ProbeDirectURL:    "https://www.baidu.com/",
			ProbeProxyURL:     "https://www.google.com/generate_204",
			SpeedtestProxyURL: "https://speed.cloudflare.com/__down?bytes=1000000",
		},
		Bootstrap: model.Bootstrap{
			ID:         "bootstrap",
			Protocol:   "udp",
			Server:     "223.5.5.5",
			ServerPort: 53,
			Strategy:   "prefer_ipv4",
		},
		Subscriptions: []model.Subscription{
			{ID: "submelo", Enabled: true, Name: "Submelo", URL: subURL, Mode: "policy"},
		},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Name: "Direct", Kind: "direct"},
			{ID: "block", Enabled: true, Name: "Block", Kind: "block"},
		},
		DNSProfiles: []model.DNSProfile{
			{ID: "manual_dns", Enabled: true, Name: "Manual DNS", Protocol: "udp", Server: "223.5.5.5", ServerPort: 53},
		},
		Rules: []model.Rule{
			{ID: "manual_rule", Enabled: true, Name: "Manual LAN", Route: "direct", DNSProfile: "manual_dns", DomainMatch: []string{"domain:internal.corp"}},
			{ID: "default", Enabled: true, Default: true, Name: "Default", Route: "direct", DNSProfile: "manual_dns"},
		},
	}
}

func TestPolicySubscriptionSyncMacOSWithWireGuardAndCoalescing(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(samplePolicyConfigJSON()))
	}))
	defer server.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	initial := basePolicyTestIntent(server.URL)

	var persistedConfig model.Intent
	saveCalls := 0
	snapshots, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		initial,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: true,
			AvailableGeo:   map[string]bool{"geosite:cn": true},
			SaveConfig: func(cfg model.Intent) error {
				saveCalls++
				persistedConfig = cfg
				return nil
			},
		},
	)
	if err != nil {
		t.Fatalf("policy UpdateWithOptions failed: %v", err)
	}
	if len(snapshots) != 1 || saveCalls != 1 {
		t.Fatalf("expected 1 snapshot and 1 SaveConfig call, got snapshots=%d saveCalls=%d", len(snapshots), saveCalls)
	}
	if issues := model.ConfigNodeIssues(persistedConfig); len(issues) > 0 {
		t.Fatalf("persisted config must not contain subscription nodes: %#v", issues)
	}

	attached, err := Attach(persistedConfig, store)
	if err != nil {
		t.Fatalf("Attach failed: %v", err)
	}
	if val := model.Validate(attached); !val.OK {
		t.Fatalf("attached intent failed validation: %#v", val.Errors)
	}

	if len(attached.Nodes) != 2 {
		t.Fatalf("expected 2 attached nodes, got %d", len(attached.Nodes))
	}
	if len(attached.WireGuardTunnels) != 1 || attached.WireGuardTunnels[0].Name != "wg-101" {
		t.Fatalf("expected synced WireGuard tunnel wg-101, got %#v", attached.WireGuardTunnels)
	}
	if len(attached.RuleSets) != 1 || attached.RuleSets[0].Format != "source" || attached.RuleSets[0].UpdateInterval != "24h" || attached.RuleSets[0].Detour == "" {
		t.Fatalf("expected synced remote rule_set ai-rules with proxy detour and 24h interval, got %#v", attached.RuleSets)
	}

	// Verify Proxy route put jp-group's node first because default="jp-group".
	var proxyRoute *model.Route
	for i := range attached.Routes {
		if attached.Routes[i].Name == "Proxy" {
			proxyRoute = &attached.Routes[i]
			break
		}
	}
	if proxyRoute == nil || len(proxyRoute.Nodes) != 2 {
		t.Fatalf("expected multi-node Proxy route, got %#v", proxyRoute)
	}
	var firstNode model.Node
	for _, n := range attached.Nodes {
		if n.ID == proxyRoute.Nodes[0] {
			firstNode = n
		}
	}
	if firstNode.Server != "jp.example.com" {
		t.Fatalf("expected selector default jp.example.com to be first in Proxy.Nodes, got %s", firstNode.Server)
	}

	// Rules: manual_rule + 4 coalesced policy rules (campus.test domains, wg CIDRs, ai-rules, geosite:cn) + default = 6 rules!
	if len(attached.Rules) != 6 {
		t.Fatalf("expected 6 rules (1 manual + 4 coalesced policy + 1 default), got %d: %#v", len(attached.Rules), attached.Rules)
	}
	if attached.Rules[0].ID != "manual_rule" {
		t.Fatalf("manual rule must stay ahead of policy rules, got %s", attached.Rules[0].ID)
	}
	// First synced rule (campus.test domains) must match dns-campus (202.120.190.208) via suffix matching!
	var campusDNSID, remoteDNSID string
	for _, d := range attached.DNSProfiles {
		if d.Server == "202.120.190.208" {
			campusDNSID = d.ID
			if d.QueryRoute != "direct" {
				t.Fatalf("campus DNS did not preserve its direct query detour: %#v", d)
			}
		}
		if d.Server == "1.1.1.1" {
			remoteDNSID = d.ID
			if d.QueryRoute != proxyRoute.ID {
				t.Fatalf("remote DNS did not preserve its Proxy query detour: %#v", d)
			}
		}
	}
	if campusDNSID == "" || attached.Rules[1].DNSProfile != campusDNSID || len(attached.Rules[1].DomainMatch) != 3 {
		t.Fatalf("expected coalesced campus rule to use campus DNS %q and 3 domains, got %#v", campusDNSID, attached.Rules[1])
	}
	// Default rule must point to Proxy route.
	lastRule := attached.Rules[len(attached.Rules)-1]
	if !lastRule.Default || lastRule.Route != proxyRoute.ID || lastRule.DNSProfile != remoteDNSID {
		t.Fatalf("expected Default rule to target Proxy route %q, got %#v", proxyRoute.ID, lastRule)
	}

	// Second refresh must produce identical IDs (deterministic stability).
	firstPassRoutes := append([]model.Route(nil), persistedConfig.Routes...)
	if _, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		attached,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: true,
			AvailableGeo:   map[string]bool{"geosite:cn": true},
			SaveConfig: func(cfg model.Intent) error {
				persistedConfig = cfg
				return nil
			},
		},
	); err != nil {
		t.Fatalf("second refresh failed: %v", err)
	}
	for i := range firstPassRoutes {
		if persistedConfig.Routes[i].ID != firstPassRoutes[i].ID {
			t.Fatalf("route ID drifted across refresh: %s -> %s", firstPassRoutes[i].ID, persistedConfig.Routes[i].ID)
		}
	}

	// Switching subscription back to "nodes" and pruning orphan policy objects restores clean manual state.
	persistedConfig.Subscriptions[0].Mode = "nodes"
	pruned, changed := PruneOrphanPolicyObjects(persistedConfig)
	if !changed {
		t.Fatal("expected PruneOrphanPolicyObjects to report changes")
	}
	if len(pruned.WireGuardTunnels) != 0 || len(pruned.RuleSets) != 0 || len(pruned.Routes) != 2 || len(pruned.Rules) != 2 {
		t.Fatalf("expected all policy objects pruned cleanly, got wg=%d rs=%d routes=%d rules=%d",
			len(pruned.WireGuardTunnels), len(pruned.RuleSets), len(pruned.Routes), len(pruned.Rules))
	}
	reattached, err := Attach(pruned, store)
	if err != nil {
		t.Fatal(err)
	}
	if val := model.Validate(reattached); !val.OK {
		t.Fatalf("pruned configuration failed validation: %#v", val.Errors)
	}
}

func TestPolicyDNSFallbackDoesNotFollowBusinessWireGuard(t *testing.T) {
	base := basePolicyTestIntent("https://sub.example/policy.json")
	raw := strings.Replace(samplePolicyConfigJSON(),
		`{"ip_cidr": ["10.8.0.0/24"], "outbound": "wg-101"}`,
		`{"domain": ["dashboard.example.test"], "outbound": "wg-101"},
      {"ip_cidr": ["10.8.0.0/24"], "outbound": "wg-101"}`, 1)
	result, err := applyPolicySubscription(base, base.Subscriptions[0], raw, nil, UpdateOptions{AllowWireGuard: true})
	if err != nil {
		t.Fatal(err)
	}
	var dashboard model.Rule
	for _, rule := range result.Candidate.Rules {
		if len(rule.DomainMatch) == 1 && rule.DomainMatch[0] == "full:dashboard.example.test" {
			dashboard = rule
			break
		}
	}
	if dashboard.ID == "" {
		t.Fatal("dashboard rule was not imported")
	}
	var profile model.DNSProfile
	for _, item := range result.Candidate.DNSProfiles {
		if item.ID == dashboard.DNSProfile {
			profile = item
			break
		}
	}
	if profile.Server != "1.1.1.1" || profile.QueryRoute == dashboard.Route {
		t.Fatalf("business WireGuard route leaked into DNS fallback: rule=%#v profile=%#v", dashboard, profile)
	}
}

func TestPolicySubscriptionSkipsWireGuardOnNonWireGuardPlatforms(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(samplePolicyConfigJSON()))
	}))
	defer server.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	initial := basePolicyTestIntent(server.URL)

	var persistedConfig model.Intent
	snapshots, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		initial,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: false,
			AvailableGeo:   map[string]bool{"geosite:cn": true},
			SaveConfig: func(cfg model.Intent) error {
				persistedConfig = cfg
				return nil
			},
		},
	)
	if err != nil {
		t.Fatalf("policy UpdateWithOptions (AllowWireGuard=false) failed: %v", err)
	}
	if len(snapshots) != 1 || snapshots[0].Skipped != 1 {
		t.Fatalf("expected 1 skipped WireGuard endpoint, got %#v", snapshots)
	}
	if len(persistedConfig.WireGuardTunnels) != 0 {
		t.Fatalf("expected 0 WireGuard tunnels when AllowWireGuard=false, got %#v", persistedConfig.WireGuardTunnels)
	}
	attached, err := Attach(persistedConfig, store)
	if err != nil {
		t.Fatal(err)
	}
	if val := model.Validate(attached); !val.OK {
		t.Fatalf("attached intent failed validation: %#v", val.Errors)
	}
}

func TestPolicySubscriptionSaveConfigFailureRollsBackNodeStore(t *testing.T) {
	currentPayload := samplePolicyConfigJSON()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(currentPayload))
	}))
	defer server.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	initial := basePolicyTestIntent(server.URL)

	var persisted model.Intent
	if _, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		initial,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: true,
			AvailableGeo:   map[string]bool{"geosite:cn": true},
			SaveConfig: func(cfg model.Intent) error {
				persisted = cfg
				return nil
			},
		},
	); err != nil {
		t.Fatalf("initial policy sync failed: %v", err)
	}
	nodesBefore, err := store.Load("submelo")
	if err != nil || len(nodesBefore) == 0 {
		t.Fatalf("expected stored nodes after initial sync: %v %#v", err, nodesBefore)
	}
	attachedBefore, err := Attach(persisted, store)
	if err != nil {
		t.Fatal(err)
	}

	// Next refresh swaps nodes completely, then SaveConfig fails -> NodeStore MUST roll back!
	currentPayload = `{
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "socks", "tag": "replacement", "server": "replacement.example.com", "server_port": 1080}
  ],
  "route": {"final": "replacement"}
}`
	_, err = UpdateWithOptions(
		context.Background(),
		server.Client(),
		attachedBefore,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: true,
			SaveConfig: func(model.Intent) error {
				return errors.New("simulated read-only config directory")
			},
		},
	)
	if err == nil {
		t.Fatalf("expected SaveConfig failure to be returned")
	}
	nodesAfter, err := store.Load("submelo")
	if err != nil {
		t.Fatalf("load nodes after rollback: %v", err)
	}
	if len(nodesAfter) != len(nodesBefore) || nodesAfter[0].ID != nodesBefore[0].ID {
		t.Fatalf("expected NodeStore to roll back to %#v, got %#v", nodesBefore, nodesAfter)
	}
	stillValid, err := Attach(persisted, store)
	if err != nil {
		t.Fatal(err)
	}
	if val := model.Validate(stillValid); !val.OK {
		t.Fatalf("persisted config + rolled-back NodeStore must still validate: %#v", val.Errors)
	}
}

func TestPolicySubscriptionRejectsRefreshWithOnlyPinnedStaleNodes(t *testing.T) {
	currentPayload := samplePolicyConfigJSON()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(currentPayload))
	}))
	defer server.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	initial := basePolicyTestIntent(server.URL)

	var persisted model.Intent
	if _, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		initial,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: false,
			AvailableGeo:   map[string]bool{"geosite:cn": true},
			SaveConfig: func(cfg model.Intent) error {
				persisted = cfg
				return nil
			},
		},
	); err != nil {
		t.Fatalf("initial sync failed: %v", err)
	}
	stored, err := store.Load("submelo")
	if err != nil || len(stored) == 0 {
		t.Fatal("expected stored nodes")
	}
	// Add a manual route referencing one subscription node so Merge pins it stale.
	persisted.Routes = append(persisted.Routes, model.Route{
		ID:      "manual_pin",
		Enabled: true,
		Name:    "Manual Pin",
		Kind:    "single",
		Node:    stored[0].ID,
	})
	attached, err := Attach(persisted, store)
	if err != nil {
		t.Fatal(err)
	}

	// Upstream returns zero valid proxy nodes and zero WireGuard endpoints.
	currentPayload = `{"outbounds": [{"type": "direct", "tag": "direct"}], "route": {"final": "direct"}}`
	saveCalled := false
	_, err = UpdateWithOptions(
		context.Background(),
		server.Client(),
		attached,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: false,
			SaveConfig: func(model.Intent) error {
				saveCalled = true
				return nil
			},
		},
	)
	if err == nil || saveCalled {
		t.Fatalf("expected stale-only policy refresh to fail without saving config, err=%v saveCalled=%v", err, saveCalled)
	}
}

func TestPolicySubscriptionNeverBroadensRulesAndPreservesMixedSelectorDefault(t *testing.T) {
	// Build a 35-level nested selector chain whose ultimate default is "direct"
	// despite mixing proxy nodes, plus rules with unsupported fields (`inbound`,
	// `process_name`, `invert`, non-OR logical, and invalid protocol clause).
	var groupOutbounds strings.Builder
	for i := 1; i <= 35; i++ {
		next := fmt.Sprintf("grp_%d", i+1)
		if i == 35 {
			next = "direct"
		}
		fmt.Fprintf(&groupOutbounds, `{"type":"selector","tag":"grp_%d","default":%q,"outbounds":[%q,"proxy_node"]},`, i, next, next)
	}
	policyJSON := fmt.Sprintf(`{
  "outbounds": [
    %s
    {"type": "direct", "tag": "direct"},
    {"type": "socks", "tag": "proxy_node", "server": "proxy.example.com", "server_port": 1080}
  ],
  "route": {
    "final": "grp_1",
    "rules": [
      {"inbound": ["tun-in"], "port": [443], "action": "reject"},
      {"process_name": ["curl"], "domain_suffix": ["blocked.example.com"], "action": "reject"},
      {"invert": true, "domain_suffix": ["safe.example.com"], "action": "reject"},
      {"type": "logical", "mode": "and", "rules": [{"port": [80]}, {"network": ["tcp"]}], "action": "reject"},
      {"protocol": ["unsupported_l7"], "port": [8443], "action": "reject"},
      {"domain_suffix": ["proxy-only.example.com"], "outbound": "proxy_node"}
    ]
  }
}`, groupOutbounds.String())

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(policyJSON))
	}))
	defer server.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	initial := basePolicyTestIntent(server.URL)

	var persisted model.Intent
	if _, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		initial,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: true,
			SaveConfig: func(cfg model.Intent) error {
				persisted = cfg
				return nil
			},
		},
	); err != nil {
		t.Fatalf("policy sync failed: %v", err)
	}

	for _, rule := range persisted.Rules {
		if rule.Default {
			if rule.Route != "direct" {
				t.Fatalf("expected nested mixed selector with default=direct to resolve Default rule to direct, got %q", rule.Route)
			}
			continue
		}
		if rule.Route == "block" {
			t.Fatalf("unsupported narrow reject rule was broadened instead of skipped: %#v", rule)
		}
	}
	if len(persisted.Rules) != 3 {
		t.Fatalf("expected manual_rule + 1 valid proxy rule + 1 Default rule (3 total), got %#v", persisted.Rules)
	}
}

func TestPruneOrphanPolicyObjectsPreservesManualInvalidDefaultRoute(t *testing.T) {
	cfg := basePolicyTestIntent("https://example.com/sub")
	cfg.Subscriptions = nil
	for i := range cfg.Rules {
		if cfg.Rules[i].Default {
			cfg.Rules[i].Route = "mistyped_manual_route"
		}
	}
	pruned, changed := PruneOrphanPolicyObjects(cfg)
	if changed {
		t.Fatalf("expected PruneOrphanPolicyObjects not to touch manual config without orphaned policy objects")
	}
	for _, r := range pruned.Rules {
		if r.Default && r.Route != "mistyped_manual_route" {
			t.Fatalf("manual invalid default route was silently rewritten to %q", r.Route)
		}
	}
	val := model.Validate(pruned)
	if val.OK {
		t.Fatalf("expected DANGLING_ROUTE validation error to remain")
	}
}

func TestPolicySubscriptionSecondPassCorrectnessInvariants(t *testing.T) {
	// 1. Mixed rule_set: ["geosite-cn", "geoip-cn"] preserves OR semantics (never ANDs domain+ip);
	// 2. Omitted route.final preserves outbounds[0] ("direct");
	// 3. urltest group sets route.Selection == "auto";
	// 4. Disabled subscription nodes are skipped in route resolution without failing validation;
	// 5. Partial DNS hints partition multi-domain rules by DNS profile.
	policyDoc := `{
  "dns": {
    "servers": [
      {"tag": "corp_dns", "type": "udp", "server": "10.0.0.53", "server_port": 53},
      {"tag": "public_dns", "type": "udp", "server": "1.1.1.1", "server_port": 53}
    ],
    "final": "public_dns",
    "rules": [
      {"domain_suffix": ["corp.internal"], "server": "corp_dns"}
    ]
  },
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "urltest", "tag": "auto_group", "outbounds": ["node_disabled", "node_ok_1", "node_ok_2"]},
    {"type": "socks", "tag": "node_disabled", "server": "disabled.example.com", "server_port": 1080},
    {"type": "socks", "tag": "node_ok_1", "server": "ok1.example.com", "server_port": 1080},
    {"type": "socks", "tag": "node_ok_2", "server": "ok2.example.com", "server_port": 1080}
  ],
  "route": {
    "rule_set": [
      {"type": "local", "tag": "geosite-cn", "path": "geosite:cn"},
      {"type": "local", "tag": "geoip-cn", "path": "geoip:cn"}
    ],
    "rules": [
      {"rule_set": ["geosite-cn", "geoip-cn"], "outbound": "direct"},
      {"domain": ["a.corp.internal", "b.public.example"], "outbound": "auto_group"}
    ]
  }
}`
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(policyDoc))
	}))
	defer server.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	initial := basePolicyTestIntent(server.URL)

	// Pre-seed node_disabled in NodeStore with Enabled=false.
	disabledNode := model.Node{
		Enabled: true, Name: "node_disabled", Type: "socks", Server: "disabled.example.com", ServerPort: 1080,
	}
	seeded := Merge("submelo", nil, []model.Node{disabledNode}, nil)
	seeded[0].Enabled = false
	if err := store.Save("submelo", seeded); err != nil {
		t.Fatal(err)
	}
	attachedInitial, err := Attach(initial, store)
	if err != nil {
		t.Fatal(err)
	}

	var persisted model.Intent
	if _, err := UpdateWithOptions(
		context.Background(),
		server.Client(),
		attachedInitial,
		store,
		root,
		"submelo",
		model.Validate,
		UpdateOptions{
			AllowWireGuard: true,
			AvailableGeo:   map[string]bool{"geosite:cn": true, "geoip:cn": true},
			SaveConfig: func(cfg model.Intent) error {
				persisted = cfg
				return nil
			},
		},
	); err != nil {
		t.Fatalf("policy sync failed: %v", err)
	}

	// Verify urltest group has Selection=="auto" and only 2 enabled nodes (excluding disabled node).
	var autoRoute *model.Route
	for i := range persisted.Routes {
		if persisted.Routes[i].Name == "auto_group" {
			autoRoute = &persisted.Routes[i]
			break
		}
	}
	if autoRoute == nil || autoRoute.Selection != "auto" || len(autoRoute.Nodes) != 2 {
		t.Fatalf("expected auto_group route with Selection=auto and 2 enabled nodes, got %#v", autoRoute)
	}

	// Verify mixed rule_set was split into separate OR rules (no rule has BOTH DomainMatch and IPMatch!).
	foundGeoSite := false
	foundGeoIP := false
	corpDNSID, publicDNSID := "", ""
	for _, dp := range persisted.DNSProfiles {
		if dp.Name == "corp_dns" {
			corpDNSID = dp.ID
		} else if dp.Name == "public_dns" {
			publicDNSID = dp.ID
		}
	}
	foundCorpDomain, foundPublicDomain := false, false
	for _, r := range persisted.Rules {
		if len(r.DomainMatch) > 0 && len(r.IPMatch) > 0 {
			t.Fatalf("rule must not AND DomainMatch and IPMatch from OR rule_set: %#v", r)
		}
		if len(r.DomainMatch) == 1 && r.DomainMatch[0] == "geosite:cn" {
			foundGeoSite = true
		}
		if len(r.IPMatch) == 1 && r.IPMatch[0] == "geoip:cn" {
			foundGeoIP = true
		}
		if len(r.DomainMatch) == 1 && r.DomainMatch[0] == "full:a.corp.internal" && r.DNSProfile == corpDNSID {
			foundCorpDomain = true
		}
		if len(r.DomainMatch) == 1 && r.DomainMatch[0] == "full:b.public.example" && r.DNSProfile == publicDNSID {
			foundPublicDomain = true
		}
		if r.Default && r.Route != "direct" {
			t.Fatalf("expected omitted route.final with direct first outbound to default to direct, got %q", r.Route)
		}
	}
	if !foundGeoSite || !foundGeoIP || !foundCorpDomain || !foundPublicDomain {
		t.Fatalf("missing expected split rules: geosite=%v geoip=%v corpDNS=%v publicDNS=%v rules=%#v",
			foundGeoSite, foundGeoIP, foundCorpDomain, foundPublicDomain, persisted.Rules)
	}
}

func TestMultiplePolicySubscriptionsPreservePrecedenceAcrossIndividualRefresh(t *testing.T) {
	srvA := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{
  "outbounds": [{"type":"socks","tag":"a_node","server":"a.example.com","server_port":1080}],
  "route": {"final":"a_node","rules":[{"domain_suffix":["shared.example.com"],"outbound":"a_node"}]}
}`))
	}))
	defer srvA.Close()
	srvB := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{
  "outbounds": [{"type":"socks","tag":"b_node","server":"b.example.com","server_port":1080}],
  "route": {"final":"b_node","rules":[{"domain_suffix":["shared.example.com"],"outbound":"b_node"}]}
}`))
	}))
	defer srvB.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	cfg := basePolicyTestIntent(srvA.URL)
	cfg.Subscriptions = []model.Subscription{
		{ID: "pol_a", Enabled: true, Name: "Policy A", Mode: "policy", URL: srvA.URL},
		{ID: "pol_b", Enabled: true, Name: "Policy B", Mode: "policy", URL: srvB.URL},
	}

	// Sync all first, then refresh pol_a alone, then pol_b alone: order MUST stay manual -> pol_a -> pol_b -> default(pol_a).
	for _, targetID := range []string{"", "pol_a", "pol_b", "pol_a"} {
		attached, err := Attach(cfg, store)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := UpdateWithOptions(
			context.Background(),
			http.DefaultClient,
			attached,
			store,
			root,
			targetID,
			model.Validate,
			UpdateOptions{
				AllowWireGuard: true,
				SaveConfig: func(next model.Intent) error {
					cfg = next
					return nil
				},
			},
		); err != nil {
			t.Fatalf("refresh %q failed: %v", targetID, err)
		}
	}

	var owners []string
	var defaultOwner string
	for _, r := range cfg.Rules {
		if r.Default {
			defaultOwner = r.SourceSubscription
			continue
		}
		owners = append(owners, r.SourceSubscription)
	}
	expected := []string{"", "pol_a", "pol_b"}
	if len(owners) != len(expected) || owners[0] != expected[0] || owners[1] != expected[1] || owners[2] != expected[2] {
		t.Fatalf("policy rule precedence drifted across refreshes: got %v, want %v", owners, expected)
	}
	if defaultOwner != "pol_a" {
		t.Fatalf("expected primary policy subscription pol_a to retain Default ownership, got %q", defaultOwner)
	}
}

func TestPolicySubscriptionThirdPassInvariants(t *testing.T) {
	t.Run("unresolved_explicit_final_rejected", func(t *testing.T) {
		doc := `{
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "socks", "tag": "ok_node", "server": "ok.example.com", "server_port": 1080}
  ],
  "route": {"final": "missing_proxy_tag"}
}`
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte(doc))
		}))
		defer srv.Close()

		root := t.TempDir()
		store := NodeStore{Directory: NodeDirectory(root)}
		cfg := basePolicyTestIntent(srv.URL)
		_, err := UpdateWithOptions(context.Background(), srv.Client(), cfg, store, root, "submelo", model.Validate, UpdateOptions{
			AllowWireGuard: true,
			SaveConfig:     func(model.Intent) error { return nil },
		})
		if err == nil {
			t.Fatalf("expected explicit unresolved route.final to fail refresh rather than silently falling back to direct")
		}
	})

	t.Run("destination_or_detour_leading_dot_invert_dns_and_selector_urltest_pool", func(t *testing.T) {
		doc := `{
  "dns": {
    "servers": [
      {"tag": "sub_dns", "type": "udp", "server": "10.1.1.1", "server_port": 53},
      {"tag": "inv_dns", "type": "udp", "server": "10.2.2.2", "server_port": 53},
      {"tag": "public_dns", "type": "udp", "server": "1.1.1.1", "server_port": 53}
    ],
    "final": "public_dns",
    "rules": [
      {"domain_suffix": [".subonly.example.com"], "server": "sub_dns"},
      {"domain_suffix": ["inverted.example.com"], "invert": true, "server": "inv_dns"},
      {"domain_suffix": ["anded.example.com"], "rule_set": ["rs_a"], "server": "inv_dns"}
    ]
  },
  "outbounds": [
    {"type": "selector", "tag": "main_select", "outbounds": ["auto_fast", "manual_backup"], "default": "auto_fast"},
    {"type": "urltest", "tag": "auto_fast", "outbounds": ["fast_1", "fast_2"]},
    {"type": "socks", "tag": "fast_1", "server": "f1.example.com", "server_port": 1080},
    {"type": "socks", "tag": "fast_2", "server": "f2.example.com", "server_port": 1080},
    {"type": "socks", "tag": "manual_backup", "server": "backup.example.com", "server_port": 1080},
    {"type": "socks", "tag": "front_hop", "server": "front.example.com", "server_port": 1080},
    {"type": "socks", "tag": "chained_exit", "server": "exit.example.com", "server_port": 1080, "detour": "front_hop"},
    {"type": "socks", "tag": "broken_detour_node", "server": "broken.example.com", "server_port": 1080, "detour": "nonexistent_hop"}
  ],
  "route": {
    "final": "main_select",
    "rule_set": [
      {"type": "remote", "tag": "rs_a", "format": "binary", "url": "https://rules.example.com/a.srs"}
    ],
    "rules": [
      {"domain_suffix": [".subonly.example.com"], "ip_cidr": ["198.51.100.0/24"], "outbound": "chained_exit"},
      {"domain": ["subonly.example.com"], "outbound": "main_select"},
      {"domain": ["a.subonly.example.com"], "outbound": "main_select"},
      {"domain": ["x.inverted.example.com", "x.anded.example.com"], "outbound": "main_select"},
      {"domain": ["broken.only"], "outbound": "broken_detour_node"}
    ]
  }
}`
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte(doc))
		}))
		defer srv.Close()

		root := t.TempDir()
		store := NodeStore{Directory: NodeDirectory(root)}
		cfg := basePolicyTestIntent(srv.URL)
		var persisted model.Intent
		if _, err := UpdateWithOptions(context.Background(), srv.Client(), cfg, store, root, "submelo", model.Validate, UpdateOptions{
			AllowWireGuard: true,
			SaveConfig: func(next model.Intent) error {
				persisted = next
				return nil
			},
		}); err != nil {
			t.Fatalf("policy sync failed: %v", err)
		}

		var mainRoute, frontRoute, chainedRoute *model.Route
		for i := range persisted.Routes {
			switch persisted.Routes[i].Name {
			case "main_select":
				mainRoute = &persisted.Routes[i]
			case "front_hop":
				frontRoute = &persisted.Routes[i]
			case "chained_exit":
				chainedRoute = &persisted.Routes[i]
			case "broken_detour_node":
				t.Fatalf("outbound with broken detour must not synthesize a single-hop route")
			}
		}
		if mainRoute == nil || mainRoute.Selection != "auto" || len(mainRoute.Nodes) != 2 {
			t.Fatalf("expected main_select -> auto_fast to scope auto pool strictly to 2 urltest nodes, got %#v", mainRoute)
		}
		if frontRoute == nil || chainedRoute == nil || chainedRoute.Detour != frontRoute.ID {
			t.Fatalf("expected chained_exit route to wire Detour=%v, got front=%#v chained=%#v",
				frontRoute, frontRoute, chainedRoute)
		}

		subDNSID, publicDNSID := "", ""
		for _, dp := range persisted.DNSProfiles {
			if dp.Name == "sub_dns" {
				subDNSID = dp.ID
			} else if dp.Name == "public_dns" {
				publicDNSID = dp.ID
			}
		}

		foundLeadDotRegex := false
		foundSplitIP := false
		for _, r := range persisted.Rules {
			if len(r.DomainMatch) > 0 && len(r.IPMatch) > 0 {
				t.Fatalf("destination OR group (domain + ip_cidr) must be split, not ANDed: %#v", r)
			}
			if len(r.DomainMatch) == 1 && r.DomainMatch[0] == `regexp:(?i)^.+\.subonly\.example\.com$` {
				foundLeadDotRegex = true
			}
			if len(r.IPMatch) == 1 && r.IPMatch[0] == "198.51.100.0/24" && r.Route == chainedRoute.ID {
				foundSplitIP = true
			}
			if len(r.DomainMatch) == 1 && r.DomainMatch[0] == "full:subonly.example.com" && r.DNSProfile != publicDNSID {
				t.Fatalf("apex domain must NOT match leading-dot .subonly.example.com DNS rule, got DNSProfile=%q", r.DNSProfile)
			}
			if len(r.DomainMatch) == 1 && r.DomainMatch[0] == "full:a.subonly.example.com" && r.DNSProfile != subDNSID {
				t.Fatalf("subdomain must match leading-dot .subonly.example.com DNS rule, got DNSProfile=%q want=%q", r.DNSProfile, subDNSID)
			}
			for _, dm := range r.DomainMatch {
				if dm == "full:x.inverted.example.com" || dm == "full:x.anded.example.com" {
					if r.DNSProfile != publicDNSID {
						t.Fatalf("inverted or AND-ed DNS rule leaked into positive DNS hint for %s: %q", dm, r.DNSProfile)
					}
				}
			}
		}
		if !foundLeadDotRegex || !foundSplitIP {
			t.Fatalf("missing leading-dot regex (%v) or split IP rule (%v): %#v", foundLeadDotRegex, foundSplitIP, persisted.Rules)
		}
	})

	t.Run("save_config_conflict_rolls_back_node_store", func(t *testing.T) {
		doc := `{
  "outbounds": [{"type":"socks","tag":"new_node","server":"new.example.com","server_port":1080}],
  "route": {"final":"new_node"}
}`
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte(doc))
		}))
		defer srv.Close()

		root := t.TempDir()
		store := NodeStore{Directory: NodeDirectory(root)}
		cfg := basePolicyTestIntent(srv.URL)
		conflictErr := fmt.Errorf("revision conflict")
		_, err := UpdateWithOptions(context.Background(), srv.Client(), cfg, store, root, "submelo", model.Validate, UpdateOptions{
			AllowWireGuard: true,
			SaveConfig: func(model.Intent) error {
				return conflictErr
			},
		})
		if err == nil {
			t.Fatalf("expected conflict error from SaveConfig")
		}
		nodes, loadErr := store.Load("submelo")
		if loadErr != nil || len(nodes) != 0 {
			t.Fatalf("expected NodeStore rollback to empty on SaveConfig failure, got nodes=%#v err=%v", nodes, loadErr)
		}
	})
}

func TestPolicySubscriptionFourthPassInvariants(t *testing.T) {
	t.Run("declared_DIRECT_selector_and_synthesized_geo_dns_hint_and_ip_is_private", func(t *testing.T) {
		doc := `{
  "dns": {
    "servers": [
      {"tag": "cn_dns", "type": "udp", "server": "223.5.5.5", "server_port": 53},
      {"tag": "proxy_dns", "type": "udp", "server": "8.8.8.8", "server_port": 53}
    ],
    "final": "proxy_dns",
    "rules": [
      {"rule_set": ["geosite-cn"], "server": "cn_dns"}
    ]
  },
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wg_linux_unsupported",
      "address": ["10.9.0.2/32"],
      "private_key": "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
      "peers": [{"address": "198.51.100.9", "port": 51820, "public_key": "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=", "allowed_ips": ["0.0.0.0/0"]}]
    }
  ],
  "outbounds": [
    {"type": "direct", "tag": "raw_direct"},
    {"type": "block", "tag": "raw_block"},
    {"type": "selector", "tag": "DIRECT", "outbounds": ["hk_proxy"], "default": "hk_proxy"},
    {"type": "socks", "tag": "hk_proxy", "server": "hk.example.com", "server_port": 1080}
  ],
  "route": {
    "final": "DIRECT",
    "rule_set": [
      {"type": "remote", "tag": "opaque_ads", "format": "binary", "url": "https://rules.example.com/ads.srs"},
      {"type": "remote", "tag": "wg_detoured_rs", "format": "binary", "url": "https://rules.example.com/secret.srs", "download_detour": "wg_linux_unsupported"},
      {"type": "local", "tag": "geosite-cn", "path": "geosite:cn"}
    ],
    "rules": [
      {"ip_is_private": true, "outbound": "raw_direct"},
      {"domain": ["extra.cn"], "rule_set": ["geosite-cn"], "outbound": "raw_direct"},
      {"domain": ["disjoint.ads.test"], "rule_set": ["opaque_ads"], "outbound": "raw_block"},
      {"rule_set": ["wg_detoured_rs"], "outbound": "DIRECT"}
    ]
  }
}`
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte(doc))
		}))
		defer srv.Close()

		root := t.TempDir()
		store := NodeStore{Directory: NodeDirectory(root)}
		cfg := basePolicyTestIntent(srv.URL)
		var persisted model.Intent
		if _, err := UpdateWithOptions(context.Background(), srv.Client(), cfg, store, root, "submelo", model.Validate, UpdateOptions{
			AllowWireGuard: false,
			AvailableGeo:   map[string]bool{}, // triggers synthesized remote geosite:cn rule-set
			SaveConfig: func(next model.Intent) error {
				persisted = next
				return nil
			},
		}); err != nil {
			t.Fatalf("policy sync failed: %v", err)
		}

		// 1. Declared selector tagged "DIRECT" wins over built-in "DIRECT" alias.
		var declaredDirectSelectorID string
		for _, rt := range persisted.Routes {
			if rt.Name == "DIRECT" && rt.Kind == "single" {
				declaredDirectSelectorID = rt.ID
			}
		}
		if declaredDirectSelectorID == "" {
			t.Fatalf("expected declared selector tagged DIRECT to create a proxy single route, got %#v", persisted.Routes)
		}

		// 2. Remote rule-set with unsupported WireGuard download_detour on Linux is NOT downgraded to direct.
		var synthGeoRSID string
		for _, rs := range persisted.RuleSets {
			if rs.Name == "wg_detoured_rs" {
				t.Fatalf("wg_detoured_rs with unsupported WG detour must not be downgraded to direct download: %#v", rs)
			}
			if rs.Name == "geosite:cn" {
				synthGeoRSID = rs.ID
			}
		}
		if synthGeoRSID == "" {
			t.Fatalf("expected synthesized remote geosite:cn rule-set")
		}

		cnDNSID := ""
		for _, dp := range persisted.DNSProfiles {
			if dp.Name == "cn_dns" {
				cnDNSID = dp.ID
			}
		}

		var privatePrefixes []netip.Prefix
		foundExtraDomain := false
		foundSynthGeoWithCNDNS := false
		for _, r := range persisted.Rules {
			if r.Default {
				if r.Route != declaredDirectSelectorID {
					t.Fatalf("expected route.final=DIRECT to resolve to declared DIRECT selector %q, got %q", declaredDirectSelectorID, r.Route)
				}
				continue
			}
			if r.Route == "block" {
				t.Fatalf("rule combining domain + opaque remote rule_set must be skipped rather than AND-corrupted: %#v", r)
			}
			if len(r.RuleSet) > 0 && len(r.DomainMatch) > 0 {
				t.Fatalf("domain + geosite-cn must preserve OR via separate rules, not AND RuleSet+DomainMatch: %#v", r)
			}
			if len(r.RuleSet) == 1 && r.RuleSet[0] == synthGeoRSID {
				if r.DNSProfile != cnDNSID {
					t.Fatalf("expected synthesized geosite:cn rule-set to retain cn_dns (%q), got %q", cnDNSID, r.DNSProfile)
				}
				foundSynthGeoWithCNDNS = true
			}
			if len(r.DomainMatch) == 1 && r.DomainMatch[0] == "full:extra.cn" {
				foundExtraDomain = true
			}
			for _, ipExpr := range r.IPMatch {
				if pfx, err := netip.ParsePrefix(ipExpr); err == nil {
					privatePrefixes = append(privatePrefixes, pfx)
				}
			}
		}
		if !foundExtraDomain || !foundSynthGeoWithCNDNS {
			t.Fatalf("expected split OR rules for extra.cn (%v) and synthesized geosite:cn with cn_dns (%v): %#v",
				foundExtraDomain, foundSynthGeoWithCNDNS, persisted.Rules)
		}

		matchesPrivate := func(raw string) bool {
			addr := netip.MustParseAddr(raw)
			for _, pfx := range privatePrefixes {
				if pfx.Contains(addr) {
					return true
				}
			}
			return false
		}
		for addrStr, want := range map[string]bool{
			"0.0.0.0":         true,
			"10.1.2.3":        true,
			"100.64.0.1":      false, // CGNAT is public in sing-box's !network.IsPublicAddr
			"100.100.100.100": false,
			"127.0.0.1":       true,
			"169.254.1.1":     true,
			"172.16.0.1":      true,
			"192.168.1.1":     true,
			"224.0.0.1":       true,
			"239.255.255.250": true,
			"240.0.0.1":       false,
			"::":              true,
			"::1":             true,
			"fd00::1":         true,
			"fe80::1":         true,
			"ff02::fb":        true,
			"2001:4860::8888": false,
		} {
			if got := matchesPrivate(addrStr); got != want {
				t.Fatalf("ip_is_private mismatch for %s: got %v, want %v", addrStr, got, want)
			}
		}
	})
}

func TestPolicySubscriptionFifthPassInvariants(t *testing.T) {
	doc := `{
  "http_clients": [
    {"tag": "proxy_hc", "detour": "0"}
  ],
  "dns": {
    "servers": [
      {"tag": "kw_dns", "type": "udp", "server": "10.10.0.1", "server_port": 53},
      {"tag": "re_dns", "type": "udp", "server": "10.10.0.2", "server_port": 53},
      {"tag": "pub_dns", "type": "udp", "server": "1.1.1.1", "server_port": 53}
    ],
    "final": "pub_dns",
    "rules": [
      {"domain_keyword": ["corpkw"], "server": "kw_dns"},
      {"domain_regex": ["^api-[0-9]+\\.example\\.org$"], "server": "re_dns"}
    ]
  },
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wg_bad_allowed",
      "address": ["10.77.0.2/32"],
      "private_key": "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
      "peers": [{"address": "198.51.100.77", "port": 51820, "public_key": "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=", "allowed_ips": ["not-a-cidr"]}]
    },
    {
      "type": "wireguard",
      "tag": "wg_empty_allowed",
      "address": ["10.78.0.2/32"],
      "private_key": "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
      "peers": [{"address": "198.51.100.78", "port": 51820, "public_key": "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="}]
    }
  ],
  "outbounds": [
    {"type": "socks", "server": "untagged-first.example.com", "server_port": 1080},
    {"type": "direct", "tag": "direct"}
  ],
  "route": {
    "rule_set": [
      {"type": "remote", "tag": "named_hc_rs", "format": "binary", "url": "https://rules.example.com/named.srs", "http_client": "proxy_hc"},
      {"type": "remote", "tag": "geosite-cn", "format": "binary", "url": "https://rules.example.com/custom-cn.srs", "http_client": "missing_hc"}
    ],
    "rules": [
      {"rule_set": ["named_hc_rs"], "outbound": "0"},
      {"rule_set": ["geosite-cn"], "outbound": "direct"},
      {"domain_keyword": ["sub.corpkw"], "outbound": "0"},
      {"domain_regex": ["^api-[0-9]+\\.example\\.org$"], "outbound": "0"}
    ]
  }
}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(doc))
	}))
	defer srv.Close()

	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	cfg := basePolicyTestIntent(srv.URL)
	var persisted model.Intent
	if _, err := UpdateWithOptions(context.Background(), srv.Client(), cfg, store, root, "submelo", model.Validate, UpdateOptions{
		AllowWireGuard: true,
		AvailableGeo:   map[string]bool{"geosite:cn": true},
		SaveConfig: func(next model.Intent) error {
			persisted = next
			return nil
		},
	}); err != nil {
		t.Fatalf("policy sync failed: %v", err)
	}

	// 1. Both invalid/missing allowed_ips WireGuard endpoints must be rejected rather than widened to 0.0.0.0/0.
	if len(persisted.WireGuardTunnels) != 0 {
		t.Fatalf("expected invalid/missing allowed_ips WG endpoints to be rejected, got %#v", persisted.WireGuardTunnels)
	}

	// 2. Untagged first proxy outbound ("0") becomes the Default route when route.final is omitted.
	var untaggedProxyRouteID string
	for _, rt := range persisted.Routes {
		if rt.SourceSubscription == "submelo" && rt.Kind == "single" {
			untaggedProxyRouteID = rt.ID
		}
	}
	if untaggedProxyRouteID == "" {
		t.Fatalf("expected route synthesized for untagged first proxy outbound, got %#v", persisted.Routes)
	}

	// 3. Named http_client "proxy_hc" -> detour "0" resolves to untaggedProxyRouteID,
	//    while rejected remote "geosite-cn" is NOT resurrected as built-in geosite:cn!
	if len(persisted.RuleSets) != 1 || persisted.RuleSets[0].Name != "named_hc_rs" || persisted.RuleSets[0].Detour != untaggedProxyRouteID {
		t.Fatalf("expected only named_hc_rs with Detour=%q, got %#v", untaggedProxyRouteID, persisted.RuleSets)
	}

	kwDNSID, reDNSID := "", ""
	for _, dp := range persisted.DNSProfiles {
		switch dp.Name {
		case "kw_dns":
			kwDNSID = dp.ID
		case "re_dns":
			reDNSID = dp.ID
		}
	}

	foundKeywordRule := false
	foundRegexRule := false
	for _, r := range persisted.Rules {
		if r.Default {
			if r.Route != untaggedProxyRouteID {
				t.Fatalf("expected omitted route.final to use untagged first proxy route %q, got %q", untaggedProxyRouteID, r.Route)
			}
			continue
		}
		for _, dm := range r.DomainMatch {
			if dm == "geosite:cn" {
				t.Fatalf("rejected remote rule_set tagged geosite-cn was resurrected as built-in GeoSite alias: %#v", r)
			}
			if dm == "sub.corpkw" {
				if r.DNSProfile != kwDNSID {
					t.Fatalf("expected domain_keyword rule to get kw_dns (%q), got %q", kwDNSID, r.DNSProfile)
				}
				foundKeywordRule = true
			}
			if dm == `regexp:^api-[0-9]+\.example\.org$` {
				if r.DNSProfile != reDNSID {
					t.Fatalf("expected domain_regex rule to get re_dns (%q), got %q", reDNSID, r.DNSProfile)
				}
				foundRegexRule = true
			}
		}
	}
	if !foundKeywordRule || !foundRegexRule {
		t.Fatalf("missing keyword (%v) or regex (%v) rules with DNS hints: %#v", foundKeywordRule, foundRegexRule, persisted.Rules)
	}
}

func TestExclusivePolicyHandoffKeepsNodesAndLastWorkingRules(t *testing.T) {
	var next string
	hits := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits++
		if r.URL.Path == "/a" {
			_, _ = w.Write([]byte(samplePolicyConfigJSON()))
			return
		}
		_, _ = w.Write([]byte(next))
	}))
	defer srv.Close()
	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	cfg := basePolicyTestIntent(srv.URL + "/a")
	yes, no := true, false
	cfg.Subscriptions = append(cfg.Subscriptions, model.Subscription{ID: "b", Enabled: true, URL: srv.URL + "/b", Mode: "policy", AutoApplyRules: &no})
	opts := UpdateOptions{ExclusivePolicy: true, AllowWireGuard: true, AllowDNSHosts: true, AvailableGeo: map[string]bool{"geosite:cn": true}, SaveConfig: func(v model.Intent) error { cfg = v; return nil }}
	update := func(id string) error {
		attached, err := Attach(cfg, store)
		if err != nil {
			t.Fatal(err)
		}
		_, err = UpdateWithOptions(context.Background(), srv.Client(), attached, store, root, id, model.Validate, opts)
		return err
	}
	if err := update("submelo"); err != nil {
		t.Fatal(err)
	}
	if hits != 1 || cfg.Rules[len(cfg.Rules)-1].SourceSubscription != "submelo" || len(cfg.WireGuardTunnels) == 0 {
		t.Fatal("expected one full import")
	}
	next = `{"outbounds":[{"type":"socks","tag":"P","server":"b.example.com","server_port":1080}],"route":{"final":"P","rules":[{"domain_suffix":["b.example.org"],"outbound":"P"}]}}`
	if err := update("b"); err != nil {
		t.Fatal(err)
	}
	both, err := Attach(cfg, store)
	if err != nil || len(SubscriptionNodes(both, "submelo")) != 2 || len(SubscriptionNodes(both, "b")) != 1 {
		t.Fatal("expected both inventories")
	}
	if cfg.Rules[len(cfg.Rules)-1].SourceSubscription != "submelo" {
		t.Fatal("nodes-only changed owner")
	}
	cfg.Subscriptions[1].AutoApplyRules = &yes
	if err := update("b"); err == nil || hits != 2 {
		t.Fatal("must reject multiple owners before fetching")
	}
	cfg.Subscriptions[0].AutoApplyRules = &no
	cfg.Subscriptions[1].AutoApplyNodes = &no
	valid := next
	next = strings.Replace(valid, "b.example.com", "unknown.example.net", 1)
	if err := update("b"); err == nil || !strings.Contains(err.Error(), "节点") {
		t.Fatalf("unavailable dependency: %v", err)
	}
	next = `{"outbounds":[{"type":"direct","tag":"direct"}]}`
	if err := update("b"); err == nil {
		t.Fatal("accepted nodes-only document as a replacement")
	}
	if cfg.Rules[len(cfg.Rules)-1].SourceSubscription != "submelo" || len(cfg.WireGuardTunnels) == 0 {
		t.Fatal("failed handoff changed old policy")
	}
	next = valid
	if err := update("b"); err != nil {
		t.Fatal(err)
	}
	if len(cfg.WireGuardTunnels) != 0 || len(cfg.Subscriptions[0].DNSHosts) != 0 || len(cfg.RuleSets) != 0 {
		t.Fatal("old policy leaked")
	}
	if cfg.Rules[0].ID != "manual_rule" || cfg.Rules[len(cfg.Rules)-1].SourceSubscription != "b" {
		t.Fatal("wrong manual or default rule")
	}
	for _, r := range cfg.Rules {
		if r.SourceSubscription == "submelo" {
			t.Fatal("stale rule")
		}
	}
	after, err := Attach(cfg, store)
	if err != nil || len(after.Nodes) != len(both.Nodes) {
		t.Fatal("lost node inventory")
	}
	for i, n := range both.Nodes {
		if after.Nodes[i].ID != n.ID || Fingerprint(after.Nodes[i]) != Fingerprint(n) {
			t.Fatal("rules-only changed nodes")
		}
	}
	cfg.Subscriptions[1].AutoApplyRules = &no
	before := hits
	if err := update("b"); err == nil || hits != before {
		t.Fatal("paused subscription downloaded data")
	}
}

func TestRulesOnlyCanReuseAnotherFeedByFingerprint(t *testing.T) {
	doc := `{"outbounds":[{"type":"socks","tag":"P","server":"node.example.com","server_port":1080}],"route":{"final":"P","rules":[{"domain_suffix":["b.example.org"],"outbound":"P"}]}}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte(doc)) }))
	defer srv.Close()
	root := t.TempDir()
	store := NodeStore{Directory: NodeDirectory(root)}
	cfg := basePolicyTestIntent(srv.URL)
	no := false
	cfg.Subscriptions[0].AutoApplyNodes = &no
	cfg.Subscriptions[0].UpdateInterval = "6h"
	cfg.Subscriptions = append(cfg.Subscriptions, model.Subscription{ID: "inventory", Enabled: true, URL: srv.URL, UpdateInterval: "6h"})
	opts := UpdateOptions{ExclusivePolicy: true, SaveConfig: func(v model.Intent) error { cfg = v; return nil }}
	if _, err := UpdateWithOptions(context.Background(), srv.Client(), cfg, store, root, "", model.Validate, opts); err != nil {
		t.Fatal(err)
	}
	full, err := Attach(cfg, store)
	if err != nil || len(full.Nodes) != 1 || full.Nodes[0].SourceSubscription != "inventory" {
		t.Fatal("expected a single node from the nodes-only feed")
	}
	found := false
	for _, r := range full.Routes {
		if r.SourceSubscription == "submelo" && len(r.PrimaryNodes()) == 1 && r.PrimaryNodes()[0] == full.Nodes[0].ID {
			found = true
		}
	}
	if !found {
		t.Fatal("no rule route bound to inventory node")
	}
}
