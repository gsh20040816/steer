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

func TestConfigurationInspectionDoesNotPublish(t *testing.T) {
	dir := t.TempDir()
	paths := EnvironmentPaths{ConfigPath: filepath.Join(dir, "config.json"), StateDirectory: filepath.Join(dir, "state"), RunDirectory: filepath.Join(dir, "run")}
	req := OperationRequest{Operation: "preview-configuration", Paths: paths, Document: DefaultConfigSeedJSON}
	resp := HandleOperation(context.Background(), req)
	if !resp.OK || !strings.Contains(string(resp.Payload), "steer-tun") || !strings.Contains(string(resp.Payload), "steer-route-direct") || !strings.Contains(string(resp.Payload), "\"loaded\":false") {
		t.Fatalf("invalid preview %s", resp.Error)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 0 {
		t.Fatal("preview touched disk")
	}
	req.Document = "{"
	if HandleOperation(context.Background(), req).OK {
		t.Fatal("invalid draft accepted")
	}
}

func TestLoadedConfigurationNeverFallsBackToCandidate(t *testing.T) {
	m := NewTunnelManager()
	req := OperationRequest{Operation: "loaded-configuration"}
	if m.HandleControl(req).OK {
		t.Fatal("offline snapshot")
	}
	const payload = `{"endpoints":[{"private_key":"HIDDEN","peers":[{"pre_shared_key":"HIDDEN","server":"192.0.2.1"}]}],"outbounds":[{"uuid":"HIDDEN","obfs":{"password":"HIDDEN"},"transport":{"path":"HIDDEN","service_name":"HIDDEN","headers":{"Authorization":"HIDDEN"}}}],"route":{"rule_set":[{"url":"HIDDEN"}]},"experimental":{"clash_api":{"external_controller":"127.0.0.1:1234","secret":"HIDDEN"}}}`
	m.engine = &boxEngine{configInput: []byte(payload)}
	m.activeConfigRaw = []byte(`{"candidate":true}`)
	resp := m.HandleControl(req)
	text := string(resp.Payload)
	if !resp.OK || !json.Valid(resp.Payload) || strings.Contains(text, "HIDDEN") || strings.Contains(text, "candidate") || !strings.Contains(text, "192.0.2.1") || !strings.Contains(text, "127.0.0.1:1234") || !strings.Contains(text, "\"loaded\":true") {
		t.Fatal("expected only redacted engine input")
	}
	if string(m.engine.configInput) != payload {
		t.Fatal("inspection mutated live input")
	}
	m.engine = nil
	if m.HandleControl(req).OK {
		t.Fatal("stale snapshot")
	}
}
