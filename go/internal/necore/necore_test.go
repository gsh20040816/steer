// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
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
