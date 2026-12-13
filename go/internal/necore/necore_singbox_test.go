// SPDX-License-Identifier: GPL-3.0-or-later
//go:build with_clash_api && with_wireguard && with_gvisor

package necore

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gsh20040816/steer/go/internal/compiler"
	"github.com/gsh20040816/steer/go/internal/generation"
	model "github.com/gsh20040816/steer/go/internal/intent"
	box "github.com/sagernet/sing-box"
)

func TestHandleOperationSingBoxNativeCheckAndSinglePublisher(t *testing.T) {
	root := t.TempDir()
	paths := EnvironmentPaths{
		ConfigPath:     filepath.Join(root, "config", "config.json"),
		StateDirectory: filepath.Join(root, "state"),
		RunDirectory:   filepath.Join(root, "run"),
	}

	loaded := HandleOperation(context.Background(), OperationRequest{
		Operation: "load-config",
		Paths:     paths,
	})
	if !loaded.OK {
		t.Fatalf("load-config failed: %+v", loaded)
	}
	var snap struct {
		Document string `json:"document"`
		Revision string `json:"revision"`
	}
	if err := json.Unmarshal(loaded.Payload, &snap); err != nil {
		t.Fatalf("decode load-config payload: %v", err)
	}

	// Enable and prepare-apply (verifies real embedded sing-box config check + NE settings).
	enabledDoc := strings.Replace(snap.Document, `"enabled": false`, `"enabled": true`, 1)
	prepared := HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-apply",
		Paths:            paths,
		Document:         enabledDoc,
		ExpectedRevision: snap.Revision,
	})
	if !prepared.OK || !prepared.Saved || prepared.Prepare == nil || !prepared.Prepare.Enabled {
		t.Fatalf("prepare-apply failed: %+v", prepared)
	}
	if prepared.Prepare.NetworkSettings == nil || prepared.Prepare.NetworkSettings.MTU != 4064 {
		t.Fatalf("expected NE MTU 4064, got %+v", prepared.Prepare.NetworkSettings)
	}
	if len(prepared.Prepare.NetworkSettings.DNSServers) != 2 {
		t.Fatalf("expected 2 NE DNS servers, got %v", prepared.Prepare.NetworkSettings.DNSServers)
	}

	// Simulate PacketTunnel extension publishing firstDir upon startup.
	firstDir := prepared.Prepare.CandidateGeneration
	meta, err := readGenerationMetadata(firstDir)
	if err != nil {
		t.Fatalf("readGenerationMetadata: %v", err)
	}
	if err := publishNECandidate(paths.RunDirectory, generation.Candidate{Directory: firstDir}, meta); err != nil {
		t.Fatalf("publishNECandidate: %v", err)
	}

	status := HandleOperation(context.Background(), OperationRequest{
		Operation:       "status",
		Paths:           paths,
		TunnelConnected: true,
	})
	if !status.OK || status.Status == nil || !status.Status.Healthy {
		t.Fatalf("status failed: %+v", status)
	}

	// Prepare a second candidate, then simulate failed tunnel start via record-apply:
	// firstDir must remain active and unpruned while secondDir is cleaned up.
	secondDoc := strings.Replace(enabledDoc, `"log_level": "warn"`, `"log_level": "info"`, 1)
	secondPrep := HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-apply",
		Paths:            paths,
		Document:         secondDoc,
		ExpectedRevision: prepared.Revision,
	})
	if !secondPrep.OK || secondPrep.Prepare == nil {
		t.Fatalf("second prepare-apply failed: %+v", secondPrep)
	}
	secondDir := secondPrep.Prepare.CandidateGeneration

	failedStart := HandleOperation(context.Background(), OperationRequest{
		Operation:       "record-apply",
		Paths:           paths,
		Applied:         false,
		Restarted:       true,
		TunnelConnected: false,
		CandidateDir:    secondDir,
		TunnelError:     "simulated startup failure",
	})
	if failedStart.OK {
		t.Fatalf("expected failed record-apply to return OK=false")
	}
	if _, err := os.Stat(firstDir); err != nil {
		t.Fatalf("expected last working generation %s to remain intact after failed startup: %v", firstDir, err)
	}
	if _, err := os.Stat(secondDir); !os.IsNotExist(err) {
		t.Fatalf("expected failed unpublished candidate %s to be cleaned up", secondDir)
	}
	if _, err := os.Stat(filepath.Join(paths.RunDirectory, "config")); !os.IsNotExist(err) {
		t.Fatalf("expected no unused run/config directory to be created")
	}
}

func TestHandleOperationPolicySubscriptionSyncAndSingBoxNativeCheck(t *testing.T) {
	policyURL := os.Getenv("STEER_LIVE_POLICY_URL")
	if policyURL == "" {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{
  "dns": {
    "servers": [
      {"tag": "remote-dns", "type": "https", "server": "1.1.1.1", "server_port": 443, "path": "/dns-query", "tls": {"enabled": true, "server_name": "one.one.one.one"}},
      {"tag": "local-dns", "type": "udp", "server": "223.5.5.5", "server_port": 53}
    ]
  },
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wg-101",
      "address": ["10.8.0.6/32"],
      "private_key": "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
      "mtu": 1420,
      "peers": [
        {
          "address": "198.51.100.10",
          "port": 51820,
          "public_key": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=",
          "allowed_ips": ["10.8.0.0/24", "10.200.64.0/22"]
        }
      ]
    }
  ],
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "selector", "tag": "proxy", "outbounds": ["auto", "hk-node", "us-node"]},
    {"type": "urltest", "tag": "auto", "outbounds": ["hk-node", "us-node"]},
    {"type": "selector", "tag": "ai", "outbounds": ["us-node"]},
    {"type": "vless", "tag": "hk-node", "server": "hk.example.com", "server_port": 443, "uuid": "00000000-0000-4000-8000-000000000001", "tls": {"enabled": true, "server_name": "hk.example.com"}},
    {"type": "trojan", "tag": "us-node", "server": "us.example.com", "server_port": 443, "password": "secret-password", "tls": {"enabled": true, "server_name": "us.example.com"}}
  ],
  "route": {
    "final": "proxy",
    "rule_set": [
      {"type": "remote", "tag": "geosite-openai", "format": "binary", "url": "https://rules.example.com/openai.srs", "download_detour": "proxy", "update_interval": "24h"},
      {"type": "remote", "tag": "geosite-cn", "format": "binary", "url": "https://rules.example.com/cn.srs"}
    ],
    "rules": [
      {"action": "sniff"},
      {"protocol": "dns", "action": "hijack-dns"},
      {"ip_cidr": ["10.8.0.0/24", "10.200.64.0/22"], "outbound": "wg-101"},
      {"rule_set": ["geosite-openai"], "outbound": "ai"},
      {"rule_set": ["geosite-cn"], "outbound": "direct"}
    ]
  }
}`))
		}))
		defer srv.Close()
		policyURL = srv.URL + "/nekobox-full.json"
	}

	root := t.TempDir()
	paths := EnvironmentPaths{
		ConfigPath:     filepath.Join(root, "config", "config.json"),
		StateDirectory: filepath.Join(root, "state"),
		RunDirectory:   filepath.Join(root, "run"),
	}

	loaded := HandleOperation(context.Background(), OperationRequest{
		Operation: "load-config",
		Paths:     paths,
	})
	if !loaded.OK {
		t.Fatalf("load-config failed: %+v", loaded)
	}
	var snap struct {
		Document string `json:"document"`
		Revision string `json:"revision"`
	}
	if err := json.Unmarshal(loaded.Payload, &snap); err != nil {
		t.Fatalf("decode load-config: %v", err)
	}

	cfg, err := model.DecodeJSON(strings.NewReader(snap.Document))
	if err != nil {
		t.Fatalf("decode seed config: %v", err)
	}
	cfg.Main.Enabled = true
	cfg.Subscriptions = append(cfg.Subscriptions, model.Subscription{
		ID:             "submelo_policy",
		Enabled:        true,
		Name:           "Submelo Policy",
		Mode:           "policy",
		URL:            policyURL,
		UpdateInterval: "6h",
	})
	var buf strings.Builder
	if err := model.EncodeJSON(&buf, cfg); err != nil {
		t.Fatalf("encode config with policy subscription: %v", err)
	}

	saved := HandleOperation(context.Background(), OperationRequest{
		Operation:        "save",
		Paths:            paths,
		Document:         buf.String(),
		ExpectedRevision: snap.Revision,
	})
	if !saved.OK || !saved.Saved {
		t.Fatalf("save policy subscription failed: %+v", saved)
	}

	updated := HandleOperation(context.Background(), OperationRequest{
		Operation: "subscription-update",
		Paths:     paths,
		ID:        "submelo_policy",
	})
	if !updated.OK {
		t.Fatalf("subscription-update policy failed: %+v", updated)
	}

	reloaded := HandleOperation(context.Background(), OperationRequest{
		Operation: "load-config",
		Paths:     paths,
	})
	if !reloaded.OK {
		t.Fatalf("reload config after policy sync failed: %+v", reloaded)
	}
	if err := json.Unmarshal(reloaded.Payload, &snap); err != nil {
		t.Fatalf("decode reloaded config: %v", err)
	}
	syncedCfg, err := model.DecodeJSON(strings.NewReader(snap.Document))
	if err != nil {
		t.Fatalf("decode synced config: %v", err)
	}
	if len(syncedCfg.RuleSets) == 0 || len(syncedCfg.Routes) < 3 || len(syncedCfg.Rules) < 3 {
		t.Fatalf("expected synced rule_sets/routes/rules, got rule_sets=%d routes=%d rules=%d",
			len(syncedCfg.RuleSets), len(syncedCfg.Routes), len(syncedCfg.Rules))
	}

	// Verify embedded sing-box 1.14.4 native check + NE network settings preserve LAN/AirDrop exclusions!
	prepared := HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-apply",
		Paths:            paths,
		Document:         snap.Document,
		ExpectedRevision: snap.Revision,
	})
	if !prepared.OK || prepared.Prepare == nil || !prepared.Prepare.Enabled {
		t.Fatalf("prepare-apply after policy sync failed: %+v", prepared)
	}
	netSettings := prepared.Prepare.NetworkSettings
	if netSettings == nil {
		t.Fatalf("expected NE network settings")
	}
	var excludedAddrs []string
	for _, item := range netSettings.IPv4ExcludedRoutes {
		excludedAddrs = append(excludedAddrs, item.DestinationAddress+"/"+item.SubnetMask)
	}
	if !slices.Contains(excludedAddrs, "192.168.0.0/255.255.0.0") {
		t.Fatalf("expected 192.168.0.0/16 LAN exclusion preserved for AirDrop/local LAN, got %v", excludedAddrs)
	}
	if !slices.Contains(excludedAddrs, "224.0.0.0/224.0.0.0") {
		t.Fatalf("expected 224.0.0.0/3 multicast+reserved exclusion preserved for Bonjour/AirDrop, got %v", excludedAddrs)
	}
	if slices.Contains(excludedAddrs, "10.0.0.0/255.0.0.0") {
		t.Fatalf("expected 10.0.0.0/8 to be split around WireGuard AllowedIPs 10.8.0.0/24 & 10.200.64.0/22, got %v", excludedAddrs)
	}
}

func TestDirectRemoteRuleSetActualInitialDownloadInSingBox(t *testing.T) {
	var downloads atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		downloads.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"version": 2, "rules": [{"domain_suffix": ["ads.example.test"]}]}`))
	}))
	defer srv.Close()

	root := t.TempDir()
	loaded := HandleOperation(context.Background(), OperationRequest{
		Operation: "load-config",
		Paths: EnvironmentPaths{
			ConfigPath:     filepath.Join(root, "config", "config.json"),
			StateDirectory: filepath.Join(root, "state"),
			RunDirectory:   filepath.Join(root, "run"),
		},
	})
	if !loaded.OK {
		t.Fatalf("load-config failed: %+v", loaded)
	}
	var snap struct {
		Document string `json:"document"`
	}
	if err := json.Unmarshal(loaded.Payload, &snap); err != nil {
		t.Fatal(err)
	}
	intent, err := model.DecodeJSON(strings.NewReader(snap.Document))
	if err != nil {
		t.Fatal(err)
	}
	intent.Main.Enabled = true
	dnsID := intent.DNSProfiles[0].ID
	intent.RuleSets = []model.RuleSet{
		{
			ID:             "direct_source_ads",
			Enabled:        true,
			Name:           "Direct Source Ads",
			Format:         "source",
			URL:            srv.URL + "/ads.json",
			UpdateInterval: "24h",
		},
	}
	intent.Rules = append([]model.Rule{
		{ID: "r_ads", Enabled: true, Name: "Ads", Route: "block", DNSProfile: dnsID, RuleSet: []string{"direct_source_ads"}},
	}, intent.Rules...)
	if val := model.Validate(intent); !val.OK {
		t.Fatalf("intent validation failed: %#v", val.Errors)
	}

	stateDir := t.TempDir()
	compiled := compiler.Compile(intent, compiler.Options{
		Target:         compiler.Target{}, // headless (no TUN fd required)
		StateDirectory: stateDir,
		ClashAPIListen: "off",
	})
	// Keep auto_detect_interface off in headless local loopback test so sing-box
	// dials 127.0.0.1 directly without binding physical interface index.
	if routeMap, ok := compiled.SingBox["route"].(map[string]any); ok {
		delete(routeMap, "auto_detect_interface")
	}
	raw, err := json.Marshal(compiled.SingBox)
	if err != nil {
		t.Fatal(err)
	}

	baseCtx := newBoxBaseContext(stateDir, nil)
	opts, err := parseSingBoxOptions(baseCtx, raw)
	if err != nil {
		t.Fatalf("parseSingBoxOptions failed: %v", err)
	}
	ctx, cancel := context.WithTimeout(baseCtx, 10*time.Second)
	defer cancel()
	instance, err := box.New(box.Options{Context: ctx, Options: opts})
	if err != nil {
		t.Fatalf("box.New failed: %v", err)
	}
	defer func() { _ = instance.Close() }()

	if err := instance.Start(); err != nil {
		t.Fatalf("sing-box Start failed downloading uncached direct remote rule-set: %v", err)
	}
	if downloads.Load() == 0 {
		t.Fatalf("expected sing-box Start to perform initial HTTP download of uncached direct rule-set")
	}
}
