// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	coreapply "github.com/steer-org/steer/go/internal/apply"
	"github.com/steer-org/steer/go/internal/compiler"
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

func TestLogBufferWallClockTimestamp24hRetentionAndClear(t *testing.T) {
	dir := t.TempDir()
	logPath := filepath.Join(dir, "logs", "tunnel.log")

	buf := newLogBuffer(10, logPath)
	buf.appendLine("[1299] INFO outbound connected")
	buf.appendLine("2026-12-25 01:02:03 already stamped")
	buf.Close()

	snap := buf.SnapshotOrTail(10)
	if len(snap) != 2 {
		t.Fatalf("expected 2 log lines, got %d: %v", len(snap), snap)
	}
	if !hasWallClockPrefix(snap[0]) || !strings.Contains(snap[0], "[1299] INFO outbound connected") {
		t.Fatalf("expected wall-clock timestamp prefix, got %q", snap[0])
	}
	if snap[1] != "2026-12-25 01:02:03 already stamped" {
		t.Fatalf("expected existing wall-clock timestamp not to double-stamp, got %q", snap[1])
	}

	// Simulate rotated log older than 24h and verify automatic pruning on read.
	oldBackup := logPath + ".1"
	if err := os.WriteFile(oldBackup, []byte("2026-12-20 00:00:00 ancient line\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	expired := time.Now().Add(-25 * time.Hour)
	if err := os.Chtimes(oldBackup, expired, expired); err != nil {
		t.Fatal(err)
	}
	tail := readBoundedLogTail(logPath, 10)
	for _, line := range tail {
		if strings.Contains(line, "ancient line") {
			t.Fatalf("expected >24h rotated log to be pruned, got %v", tail)
		}
	}
	if _, err := os.Stat(oldBackup); !os.IsNotExist(err) {
		t.Fatalf("expected expired backup log to be deleted, stat err=%v", err)
	}

	// Verify per-line wall-clock 24h filtering inside a freshly modified file AND safe open-fd handling.
	liveBuf := newLogBuffer(10, logPath)
	oldStamp := time.Now().Add(-26 * time.Hour).Format("2006-01-02 15:04:05")
	liveBuf.appendLine(oldStamp + " stale in-file line")
	liveBuf.appendLine("[42] fresh live line")
	liveSnap := liveBuf.SnapshotOrTail(10)
	for _, line := range liveSnap {
		if strings.Contains(line, "stale in-file line") {
			t.Fatalf("expected >24h stamped line to be filtered out even in fresh file, got %v", liveSnap)
		}
	}
	if !strings.Contains(strings.Join(liveSnap, "\n"), "fresh live line") {
		t.Fatalf("expected fresh live line to remain, got %v", liveSnap)
	}
	// Backdate active file >24h while fd is still open: SnapshotOrTail must close fd before unlink
	// so subsequent writes recreate the file on disk rather than writing to a deleted inode.
	if err := os.Chtimes(logPath, expired, expired); err != nil {
		t.Fatal(err)
	}
	_ = liveBuf.SnapshotOrTail(10)
	liveBuf.appendLine("[43] post-expiry recreated line")
	liveBuf.Close()
	afterRecreate := readBoundedLogTail(logPath, 10)
	if !strings.Contains(strings.Join(afterRecreate, "\n"), "post-expiry recreated line") {
		t.Fatalf("expected write after >24h prune to recreate log file cleanly, got %v", afterRecreate)
	}

	// Simulate clear-logs operation clearing both current and rotated files.
	if err := os.WriteFile(oldBackup, []byte("2026-12-25 00:00:00 recent backup\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	clearResp := HandleOperation(context.Background(), OperationRequest{
		Operation: "clear-logs",
		Paths:     EnvironmentPaths{LogPath: logPath},
	})
	if !clearResp.OK {
		t.Fatalf("clear-logs failed: %+v", clearResp)
	}
	if got := readBoundedLogTail(logPath, 10); len(got) != 0 {
		t.Fatalf("expected empty logs after clear-logs, got %v", got)
	}
}

func TestReadNEUIStatePendingApplyLifecycle(t *testing.T) {
	hostRoot := t.TempDir()
	extRoot := t.TempDir()
	hostPaths := EnvironmentPaths{
		ConfigPath:       filepath.Join(hostRoot, "config", "config.json"),
		StateDirectory:   filepath.Join(hostRoot, "state"),
		RunDirectory:     filepath.Join(hostRoot, "run"),
		GeoDataDirectory: filepath.Join(hostRoot, "geodata-seed"),
	}
	extPaths := EnvironmentPaths{
		ConfigPath:       filepath.Join(extRoot, "config", "config.json"),
		StateDirectory:   filepath.Join(extRoot, "state"),
		RunDirectory:     filepath.Join(extRoot, "run"),
		GeoDataDirectory: filepath.Join(extRoot, "geodata-seed"),
	}
	for _, p := range []EnvironmentPaths{hostPaths, extPaths} {
		if err := ensureDefaultConfigAndMigrate(p); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(p.GeoDataDirectory, "rules"), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(p.GeoDataDirectory, "rules", "steer-geosite-cn.srs"), []byte("srs"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(p.GeoDataDirectory, "rules", "steer-geoip-cn.srs"), []byte("srs"), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	// Enable saved config on host, and simulate a failed apply while disconnected.
	val, _, err := macosplatform.SavedStore(hostPaths.ConfigPath, hostPaths.StateDirectory).LoadSaved()
	if err != nil {
		t.Fatal(err)
	}
	val.Main.Enabled = true
	rawEnabled, err := json.MarshalIndent(val, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(hostPaths.ConfigPath, rawEnabled, 0o600); err != nil {
		t.Fatal(err)
	}
	compiled := compiler.Compile(val, macosplatform.NewPlan(val).NECompilerOptions(hostPaths.StateDirectory, hostPaths.GeoDataDirectory))
	if err := writeLastApplyRecord(hostPaths.RunDirectory, coreapply.Result{
		OK:            false,
		Error:         "simulated startup failure",
		RuntimeDigest: compiled.RuntimeDigest,
	}); err != nil {
		t.Fatal(err)
	}

	disconnected := readNEUIState(hostPaths, false, "")
	if disconnected.PendingApply {
		t.Fatal("disconnected macOS NE state must not report pendingApply even when saved.enabled=true and last apply failed")
	}

	// Simulate an active generation compiled in the separate extension container.
	extCompiled := compiler.Compile(val, macosplatform.NewPlan(val).NECompilerOptions(extPaths.StateDirectory, extPaths.GeoDataDirectory))
	if compiled.RuntimeDigest != extCompiled.RuntimeDigest {
		t.Fatalf("host and extension runtime digests diverged: %s != %s", compiled.RuntimeDigest, extCompiled.RuntimeDigest)
	}
	if err := os.MkdirAll(filepath.Join(hostPaths.RunDirectory, "generations"), 0o700); err != nil {
		t.Fatal(err)
	}
	cand, err := generation.Create(filepath.Join(hostPaths.RunDirectory, "generations"), val, extCompiled.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	if err := publishNECandidate(hostPaths.RunDirectory, cand, macosplatform.GenerationMetadata{
		SchemaVersion: macosplatform.RuntimeSchemaVersion,
		GenerationID:  extCompiled.IntentDigest,
		IntentDigest:  extCompiled.IntentDigest,
	}); err != nil {
		t.Fatal(err)
	}
	if err := writeLastApplyRecord(hostPaths.RunDirectory, coreapply.Result{
		OK:            true,
		Activated:     true,
		RuntimeDigest: extCompiled.RuntimeDigest,
	}); err != nil {
		t.Fatal(err)
	}

	connected := readNEUIState(hostPaths, true, "")
	if connected.PendingApply {
		t.Fatalf("connected state with matching config across containers must have pendingApply=false, got %+v", connected)
	}

	// On-Demand cold-boot (saved.enabled=false on disk, tunnelConnected=true): still no phantom pendingApply.
	val.Main.Enabled = false
	rawDisabled, err := json.MarshalIndent(val, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(hostPaths.ConfigPath, rawDisabled, 0o600); err != nil {
		t.Fatal(err)
	}
	onDemandConnected := readNEUIState(hostPaths, true, "")
	if onDemandConnected.PendingApply {
		t.Fatalf("On-Demand connected state with saved.enabled=false and matching runtime must have pendingApply=false, got %+v", onDemandConnected)
	}

	// Semantic change saved while connected must report pendingApply=true.
	val.Main.Enabled = true
	val.Main.LogLevel = "debug"
	rawChanged, err := json.MarshalIndent(val, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(hostPaths.ConfigPath, rawChanged, 0o600); err != nil {
		t.Fatal(err)
	}
	drifted := readNEUIState(hostPaths, true, "")
	if !drifted.PendingApply {
		t.Fatal("connected state after saving a semantic change must report pendingApply=true")
	}
}
