// SPDX-License-Identifier: GPL-3.0-or-later
//go:build with_clash_api && with_wireguard && with_gvisor

package necore

import (
	"bytes"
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

	box "github.com/sagernet/sing-box"
	"github.com/steer-org/steer/go/internal/compiler"
	"github.com/steer-org/steer/go/internal/generation"
	model "github.com/steer-org/steer/go/internal/intent"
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

	// The system extension sees a different container. It may only rebuild
	// the typed configuration and must not trust the host generation path.
	other := t.TempDir()
	private := EnvironmentPaths{ConfigPath: filepath.Join(other, "config.json"), StateDirectory: filepath.Join(other, "state"), RunDirectory: filepath.Join(other, "run")}
	if err := os.WriteFile(private.ConfigPath, []byte(enabledDoc), 0600); err != nil {
		t.Fatal(err)
	}
	request := OperationRequest{Operation: "prepare-provider", Paths: private, CandidateDir: prepared.Prepare.CandidateGeneration, ExpectedRevision: "stale"}
	if HandleOperation(context.Background(), request).OK {
		t.Fatal("accepted mismatched intent digest")
	}
	request.ExpectedRevision = prepared.Prepare.IntentDigest
	recompiled := HandleOperation(context.Background(), request)
	if !recompiled.OK || recompiled.Prepare == nil || recompiled.Prepare.IntentDigest != request.ExpectedRevision ||
		filepath.Dir(recompiled.Prepare.CandidateGeneration) != filepath.Join(private.RunDirectory, "generations") {
		t.Fatalf("private generation failed: %s", recompiled.Error)
	}

	// On-Demand read-only preparation must work even when saved config has enabled=false,
	// without mutating the saved file on disk, and prepare-provider must honor Enabled=true
	// only when the expected intent digest matches.
	odRoot := t.TempDir()
	odPaths := EnvironmentPaths{
		ConfigPath:     filepath.Join(odRoot, "config", "config.json"),
		StateDirectory: filepath.Join(odRoot, "state"),
		RunDirectory:   filepath.Join(odRoot, "run"),
	}
	initOD := HandleOperation(context.Background(), OperationRequest{Operation: "load-config", Paths: odPaths})
	if !initOD.OK {
		t.Fatalf("ondemand init load-config failed: %s", initOD.Error)
	}
	beforeDisk, err := os.ReadFile(odPaths.ConfigPath)
	if err != nil {
		t.Fatal(err)
	}
	odPrep := HandleOperation(context.Background(), OperationRequest{Operation: "prepare-ondemand", Paths: odPaths})
	if !odPrep.OK || odPrep.Prepare == nil || odPrep.Prepare.IntentDigest == "" || odPrep.Prepare.NetworkSettings == nil {
		t.Fatalf("prepare-ondemand failed: %+v", odPrep)
	}
	afterDisk, err := os.ReadFile(odPaths.ConfigPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(beforeDisk, afterDisk) {
		t.Fatal("prepare-ondemand mutated saved config on disk")
	}
	odPrivateRoot := t.TempDir()
	odPrivate := EnvironmentPaths{
		ConfigPath:     filepath.Join(odPrivateRoot, "config.json"),
		StateDirectory: filepath.Join(odPrivateRoot, "state"),
		RunDirectory:   filepath.Join(odPrivateRoot, "run"),
	}
	if err := os.WriteFile(odPrivate.ConfigPath, beforeDisk, 0600); err != nil {
		t.Fatal(err)
	}
	if HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-provider",
		Paths:            odPrivate,
		ExpectedRevision: odPrep.Prepare.IntentDigest,
	}).OK {
		t.Fatal("prepare-provider should reject disabled config when Enabled flag is not set")
	}
	forceEnabled := true
	if HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-provider",
		Paths:            odPrivate,
		ExpectedRevision: "stale",
		Enabled:          &forceEnabled,
	}).OK {
		t.Fatal("prepare-provider with Enabled=true should still reject mismatched digest")
	}
	odBoot := HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-provider",
		Paths:            odPrivate,
		ExpectedRevision: odPrep.Prepare.IntentDigest,
		Enabled:          &forceEnabled,
	})
	if !odBoot.OK || odBoot.Prepare == nil || odBoot.Prepare.CandidateGeneration == "" {
		t.Fatalf("prepare-provider On-Demand cold boot failed: %+v", odBoot)
	}
	firstDir := prepared.Prepare.CandidateGeneration
	confirm := OperationRequest{Operation: "record-apply", Paths: paths, Applied: true, TunnelConnected: true,
		ExpectedRevision: request.ExpectedRevision, CandidateDir: recompiled.Prepare.CandidateGeneration}
	if HandleOperation(context.Background(), confirm).OK {
		t.Fatal("published foreign generation")
	}
	confirm.CandidateDir = firstDir
	if result := HandleOperation(context.Background(), confirm); !result.OK {
		t.Fatalf("confirm failed: %s", result.Error)
	}

	status := HandleOperation(context.Background(), OperationRequest{
		Operation:       "status",
		Paths:           paths,
		TunnelConnected: true,
	})
	if !status.OK || status.Status == nil || !status.Status.Healthy {
		t.Fatalf("status failed: %+v", status)
	}

	if stopped := readNERuntimeStatus(paths, false, "", nil); stopped.Healthy || stopped.GenerationID == "" || stopped.Error != "" {
		t.Fatalf("previous run should not make a disconnected session abnormal: %+v", stopped)
	}
	if failed := readNERuntimeStatus(paths, false, "provider failed", nil); failed.Error != "provider failed" {
		t.Fatalf("explicit failure was lost: %+v", failed)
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
    "rules": [{"ip_accept_any": true, "server": "dns-hosts"}],
    "servers": [
      {"tag": "dns-hosts", "type": "hosts", "predefined": {"internal.test": "10.8.0.3"}},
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
	if os.Getenv("STEER_LIVE_POLICY_URL") == "" {
		if len(syncedCfg.Subscriptions) != 1 || !slices.Equal(syncedCfg.Subscriptions[0].DNSHosts["internal.test"], []string{"10.8.0.3"}) {
			t.Fatal("expected macOS to persist the policy's inline DNS hosts")
		}
	}
	if len(syncedCfg.RuleSets) == 0 || len(syncedCfg.Routes) < 3 || len(syncedCfg.Rules) < 3 {
		t.Fatalf("expected synced rule_sets/routes/rules, got rule_sets=%d routes=%d rules=%d",
			len(syncedCfg.RuleSets), len(syncedCfg.Routes), len(syncedCfg.Rules))
	}

	// Verify embedded sing-box 1.14.4 native check + NE network settings preserve LAN exclusions and leave link-local/multicast untouched!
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
		t.Fatalf("expected 192.168.0.0/16 LAN exclusion preserved for local LAN, got %v", excludedAddrs)
	}
	if slices.Contains(excludedAddrs, "224.0.0.0/224.0.0.0") || slices.Contains(excludedAddrs, "169.254.0.0/255.255.0.0") {
		t.Fatalf("expected link-local and multicast/reserved ranges omitted from NE excluded routes so enforceRoutes does not pin them to en0, got %v", excludedAddrs)
	}
	for _, item := range netSettings.IPv6ExcludedRoutes {
		if item.DestinationAddress == "fe80::" || item.DestinationAddress == "ff00::" {
			t.Fatalf("expected IPv6 link-local/multicast omitted from NE excluded routes for AWDL/iPhone Mirroring safety, got %v", netSettings.IPv6ExcludedRoutes)
		}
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

func TestSubscriptionReloadOnlyForLiveChanges(t *testing.T) {
	root := t.TempDir()
	paths := EnvironmentPaths{ConfigPath: filepath.Join(root, "config", "config.json"), StateDirectory: filepath.Join(root, "state"), RunDirectory: filepath.Join(root, "run")}
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		_, _ = w.Write([]byte(`{"outbounds":[{"type":"direct","tag":"direct"},{"type":"block","tag":"block"}],"route":{"final":"direct","rules":[{"domain_suffix":["example.org"],"outbound":"block"}]}}`))
	}))
	defer server.Close()
	ctx := context.Background()
	loaded := HandleOperation(ctx, OperationRequest{Operation: "load-config", Paths: paths})
	var snap struct {
		Document string
		Revision string
	}
	if err := json.Unmarshal(loaded.Payload, &snap); err != nil {
		t.Fatal(err)
	}
	cfg, err := model.DecodeJSON(strings.NewReader(snap.Document))
	if err != nil {
		t.Fatal(err)
	}
	cfg.Main.Enabled = true
	off := false
	cfg.Subscriptions = []model.Subscription{{ID: "full", URL: server.URL, Enabled: true, Mode: "policy", AutoApplyNodes: &off, UpdateInterval: "6h"}}
	var doc strings.Builder
	if err := model.EncodeJSON(&doc, cfg); err != nil {
		t.Fatal(err)
	}
	first := HandleOperation(ctx, OperationRequest{Operation: "prepare-apply", Paths: paths, Document: doc.String(), ExpectedRevision: snap.Revision})
	if !first.OK || first.Prepare == nil {
		t.Fatal(first.Error)
	}
	publish := func(dir string) {
		meta, err := readGenerationMetadata(dir)
		if err != nil {
			t.Fatal(err)
		}
		if err := publishNECandidate(paths.RunDirectory, generation.Candidate{Directory: dir}, meta); err != nil {
			t.Fatal(err)
		}
	}
	publish(first.Prepare.CandidateGeneration)
	// Connected refreshes, including manual ones, now require a live provider.
	engine, err := startSingBoxEngine([]byte(`{"log":{"disabled":true},"outbounds":[{"type":"direct","tag":"direct"}]}`), root, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	original := DefaultTunnelManager
	DefaultTunnelManager = &TunnelManager{engine: engine, paths: paths, activeValue: cfg}
	defer func() { DefaultTunnelManager = original }()
	req := OperationRequest{Operation: "subscription-update", Paths: paths, TunnelConnected: true}
	updated := HandleOperation(ctx, req)
	if !updated.OK || updated.Prepare == nil || calls.Load() != 1 {
		t.Fatalf("due update should stage one reload: %s", updated.Error)
	}
	if next := HandleOperation(ctx, req); !next.OK || next.Prepare != nil || calls.Load() != 1 {
		t.Fatal("not due but fetched twice")
	}
	req.ID = "full"
	if next := HandleOperation(ctx, req); !next.OK || next.Prepare != nil {
		t.Fatal("pending changes must not be activated")
	}
	publish(updated.Prepare.CandidateGeneration)
	if next := HandleOperation(ctx, req); !next.OK || next.Prepare != nil {
		t.Fatal("identical refresh should leave connections alone")
	}
	req.TunnelConnected = false
	if next := HandleOperation(ctx, req); !next.OK || next.Prepare != nil {
		t.Fatal("offline refresh must never start the VPN")
	}
}

func TestProviderSubscriptionUsesPrivateDNSAndRouting(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		calls.Add(1)
		if !strings.HasPrefix(req.Host, "example.com:") {
			t.Error("original host lost")
		}
		_, _ = w.Write([]byte("ok"))
	}))
	defer server.Close()
	dir := t.TempDir()
	raw := []byte(`{"log":{"disabled":true},"dns":{"servers":[{"type":"hosts","tag":"static","predefined":{"example.com":"127.0.0.1"}}]},"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rules":[{"inbound":["steer-tun"],"action":"sniff"},{"inbound":["steer-tun"],"action":"resolve"},{"ip_cidr":"127.0.0.1/32","outbound":"direct"},{"action":"reject"}]}}`)
	engine, err := startSingBoxEngine(raw, dir, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	m := NewTunnelManager()
	m.paths = EnvironmentPaths{RunDirectory: dir}
	m.engine = engine
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	transport := m.subscriptionTransport(ctx, m.paths)
	if transport == nil || m.subscriptionTransport(ctx, EnvironmentPaths{}) != nil {
		t.Fatal("router mismatch")
	}
	transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	client := &http.Client{Transport: transport, Timeout: 3 * time.Second}
	endpoint := strings.Replace(server.URL, "127.0.0.1", "example.com", 1)
	resp, err := client.Get(endpoint)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 || calls.Load() != 1 {
		t.Fatal("private feed was not reached")
	}
	if _, err := client.Get(strings.Replace(endpoint, "example.com", "wrong.invalid", 1)); err == nil {
		t.Fatal("rejected destination reachable")
	}
	cancel()
	if _, err := client.Get(endpoint); err == nil {
		t.Fatal("cancelled transport connected")
	}
}
