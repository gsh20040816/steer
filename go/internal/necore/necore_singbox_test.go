// SPDX-License-Identifier: GPL-3.0-or-later
//go:build with_clash_api && with_wireguard && with_gvisor

package necore

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/gsh20040816/steer/go/internal/generation"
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
