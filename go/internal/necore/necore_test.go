// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/steer-org/steer/go/internal/generation"
	macosplatform "github.com/steer-org/steer/go/internal/platform/macos"
)

func TestHandleOperationUntaggedLifecycle(t *testing.T) {
	root := t.TempDir()
	paths := EnvironmentPaths{
		ConfigPath:     filepath.Join(root, "config", "config.json"),
		StateDirectory: filepath.Join(root, "state"),
		RunDirectory:   filepath.Join(root, "run"),
		LogPath:        filepath.Join(root, "run", "logs", "tunnel.log"),
	}

	// 1. Auto-seed initial config and load it.
	loaded := HandleOperation(context.Background(), OperationRequest{
		Operation: "load-config",
		Paths:     paths,
	})
	if !loaded.OK || loaded.Revision == "" {
		t.Fatalf("load-config failed: %+v", loaded)
	}
	var snap struct {
		Document string `json:"document"`
		Revision string `json:"revision"`
	}
	if err := json.Unmarshal(loaded.Payload, &snap); err != nil {
		t.Fatalf("decode load-config payload: %v", err)
	}

	// 2. Revision conflict guard works.
	conflict := HandleOperation(context.Background(), OperationRequest{
		Operation:        "save",
		Paths:            paths,
		Document:         snap.Document,
		ExpectedRevision: "sha256-stale",
	})
	if conflict.OK || conflict.ErrorCode != ErrorRevisionConflict {
		t.Fatalf("expected REVISION_CONFLICT, got %+v", conflict)
	}

	// 3. Disabling via prepare-apply omits network_settings instead of emitting null arrays.
	disabledPrepared := HandleOperation(context.Background(), OperationRequest{
		Operation:        "prepare-apply",
		Paths:            paths,
		Document:         snap.Document,
		ExpectedRevision: snap.Revision,
	})
	if !disabledPrepared.OK || disabledPrepared.Prepare == nil || disabledPrepared.Prepare.Enabled {
		t.Fatalf("disabled prepare-apply failed: %+v", disabledPrepared)
	}
	if disabledPrepared.Prepare.NetworkSettings != nil {
		t.Fatalf("disabled prepare-apply must omit NetworkSettings, got %+v", disabledPrepared.Prepare.NetworkSettings)
	}
	rawDisabled, _ := json.Marshal(disabledPrepared)
	if strings.Contains(string(rawDisabled), `"network_settings"`) {
		t.Fatalf("expected network_settings to be omitted when disabled: %s", string(rawDisabled))
	}

	// 4. Node parse & export round-trip.
	imported := HandleOperation(context.Background(), OperationRequest{
		Operation: "parse-nodes",
		Document:  "socks://192.0.2.10:1080#ExampleSocks\n",
	})
	if !imported.OK {
		t.Fatalf("parse-nodes failed: %+v", imported)
	}

	// 5. Versions reports embedded sing-box and tags (including with_naive_outbound).
	vers := HandleOperation(context.Background(), OperationRequest{
		Operation: "versions",
		Paths:     paths,
	})
	if !vers.OK || !strings.Contains(string(vers.Payload), "with_naive_outbound") {
		t.Fatalf("versions failed: %s", string(vers.Payload))
	}

	// 6. Bounded log rotation and tail reading works.
	buf := newLogBuffer(50, paths.LogPath)
	chunk := strings.Repeat("x", 1024)
	for i := 0; i < 700; i++ {
		buf.appendLine(chunk)
	}
	buf.appendLine("final-tail-marker")
	buf.Close()
	if _, err := os.Stat(paths.LogPath + ".1"); err != nil {
		t.Fatalf("expected rotated tunnel.log.1 to exist: %v", err)
	}
	logsResp := HandleOperation(context.Background(), OperationRequest{
		Operation: "logs",
		Paths:     paths,
	})
	if !logsResp.OK || !strings.Contains(string(logsResp.Payload), "final-tail-marker") {
		t.Fatalf("expected logs tail to include final-tail-marker: %s", string(logsResp.Payload))
	}
}

func TestLegacyLaunchDaemonImportForcesDisabledWhenLaunchdPresent(t *testing.T) {
	legacyRoot := t.TempDir()
	if err := os.MkdirAll(filepath.Join(legacyRoot, "config"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(legacyRoot, "state", "nodes"), 0o700); err != nil {
		t.Fatal(err)
	}
	enabledLegacy := strings.Replace(DefaultConfigSeedJSON, `"enabled": false`, `"enabled": true`, 1)
	enabledLegacy = strings.Replace(enabledLegacy, `"log_level": "warn"`, `"log_level": "info"`, 1)
	if err := os.WriteFile(filepath.Join(legacyRoot, "config", "config.json"), []byte(enabledLegacy), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacyRoot, "state", "nodes", "sub1.json"), []byte("[]\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacyRoot, "launchd-installed"), []byte("1"), 0o600); err != nil {
		t.Fatal(err)
	}

	appGroup := t.TempDir()
	paths := EnvironmentPaths{
		ConfigPath:             filepath.Join(appGroup, "config", "config.json"),
		StateDirectory:         filepath.Join(appGroup, "state"),
		RunDirectory:           filepath.Join(appGroup, "run"),
		LegacySupportDirectory: legacyRoot,
	}
	loaded := HandleOperation(context.Background(), OperationRequest{
		Operation: "load-config",
		Paths:     paths,
	})
	if !loaded.OK {
		t.Fatalf("load-config with legacy import failed: %+v", loaded)
	}
	rawImported, err := os.ReadFile(paths.ConfigPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(rawImported), `"log_level": "info"`) || !strings.Contains(string(rawImported), `"enabled": false`) {
		t.Fatalf("expected legacy import with active LaunchDaemon to preserve settings and force enabled=false: %s", string(rawImported))
	}
	if _, err := os.Stat(filepath.Join(paths.StateDirectory, "nodes", "sub1.json")); err != nil {
		t.Fatalf("expected legacy subscription state to be copied: %v", err)
	}
	hasLegacy := HandleOperation(context.Background(), OperationRequest{
		Operation: "has-legacy-launchdaemon",
		Paths:     paths,
	})
	if !hasLegacy.OK || !strings.Contains(string(hasLegacy.Payload), `"present":true`) {
		t.Fatalf("expected has-legacy-launchdaemon present=true, got %s", string(hasLegacy.Payload))
	}
}

func TestStartNetworkSettingsReprojectsFromCurrentPlatformPlan(t *testing.T) {
	root := t.TempDir()
	paths := EnvironmentPaths{
		ConfigPath:     filepath.Join(root, "config", "config.json"),
		StateDirectory: filepath.Join(root, "state"),
		RunDirectory:   filepath.Join(root, "run"),
	}
	rPaths := generationPaths(paths.RunDirectory, paths.StateDirectory)
	genDir := filepath.Join(rPaths.GenerationsDirectory, "gen-1")
	if err := os.MkdirAll(genDir, 0o700); err != nil {
		t.Fatal(err)
	}
	plan := macosplatform.Plan{
		PrivateRuleRoutes: []string{"10.8.0.0/24"},
		SchemaVersion:     3,
		Resources: macosplatform.Resources{
			TunAddresses: []string{"198.18.0.1/30", "fdfe:dcba:9876::1/126"},
		},
	}
	if err := generation.WriteJSON(filepath.Join(genDir, "platform.json"), plan); err != nil {
		t.Fatal(err)
	}
	// Simulate a stale network-settings.json saved by an older Steer release
	// that included 8000::/1 and excluded fe80::/10.
	stale := `{"capture_private_rules":true,"tunnel_remote_address":"192.0.2.1","mtu":4064,"ipv4_addresses":["198.18.0.1"],"ipv4_subnet_masks":["255.255.255.252"],"ipv4_included_routes":[],"ipv4_excluded_routes":[{"destination_address":"169.254.0.0","subnet_mask":"255.255.0.0"}],"ipv6_addresses":["fdfe:dcba:9876::1"],"ipv6_prefix_lengths":[126],"ipv6_included_routes":[{"destination_address":"8000::","network_prefix_length":1}],"ipv6_excluded_routes":[{"destination_address":"fe80::","network_prefix_length":10}],"dns_servers":["198.18.0.2","fdfe:dcba:9876::2"],"match_domains":[""]}`
	if err := os.WriteFile(filepath.Join(genDir, "network-settings.json"), []byte(stale), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := rPaths.Publish(macosplatform.PreparedGeneration{
		Candidate: generation.Candidate{Directory: genDir},
		Metadata: macosplatform.GenerationMetadata{
			SchemaVersion: macosplatform.RuntimeSchemaVersion,
			GenerationID:  "gen-1",
			IntentDigest:  "sha256-test",
		},
	}); err != nil {
		t.Fatal(err)
	}

	resp := HandleOperation(context.Background(), OperationRequest{
		Operation: "network-settings",
		Paths:     paths,
	})
	if !resp.OK {
		t.Fatalf("network-settings failed: %+v", resp)
	}
	var settings macosplatform.NENetworkSettings
	if err := json.Unmarshal(resp.Payload, &settings); err != nil {
		t.Fatalf("decode network settings: %v", err)
	}
	if !settings.CapturePrivateRules {
		t.Fatalf("expected capture_private_rules=true from current platform.json")
	}
	foundPrivate := false
	for _, r := range settings.IPv4IncludedRoutes {
		if r.DestinationAddress == "10.8.0.0" && r.SubnetMask == "255.255.255.0" {
			foundPrivate = true
		}
	}
	if !foundPrivate {
		t.Fatalf("expected 10.8.0.0/24 in IPv4IncludedRoutes from current platform.json")
	}
	for _, r := range settings.IPv6ExcludedRoutes {
		if r.DestinationAddress == "fe80::" || r.DestinationAddress == "ff00::" {
			t.Fatalf("stale IPv6 excluded route leaked through: %+v", r)
		}
	}
	for _, r := range settings.IPv4ExcludedRoutes {
		if r.DestinationAddress == "169.254.0.0" || r.DestinationAddress == "224.0.0.0" {
			t.Fatalf("stale IPv4 excluded route leaked through: %+v", r)
		}
	}
}
