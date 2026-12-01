// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/gsh20040816/steer/go/internal/geodata"
	model "github.com/gsh20040816/steer/go/internal/intent"
	linuxplatform "github.com/gsh20040816/steer/go/internal/platform/linux"
)

func TestUsageUsesInstalledProductName(t *testing.T) {
	message := usage().Error()
	if !strings.HasPrefix(message, "usage: steer ") || strings.Contains(message, "steer-linux") {
		t.Fatalf("Linux usage exposes the source target name: %s", message)
	}
	if err := runSubscription(nil); err == nil || !strings.HasPrefix(err.Error(), "usage: steer subscription ") {
		t.Fatalf("subscription usage does not use installed product name: %v", err)
	}
}

func TestRunServiceDisabledConfigurationExitsCleanly(t *testing.T) {
	root := t.TempDir()
	configPath := filepath.Join(root, "config.json")
	if _, err := linuxplatform.SavedStore(configPath, filepath.Join(filepath.Dir(configPath), "state")).Save(webTestIntent(), ""); err != nil {
		t.Fatal(err)
	}
	nftPath := filepath.Join(root, "nft")
	if err := os.WriteFile(nftPath, []byte("#!/bin/sh\nprintf '%s' '{\"nftables\":[]}'\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := runService([]string{
		"-config", configPath,
		"-run-dir", filepath.Join(root, "run"),
		"-state-dir", filepath.Join(root, "state"),
		"-nft", nftPath,
	}); err != nil {
		t.Fatalf("disabled service entered a failure path: %v", err)
	}
}

func TestRunServiceLoadsFirewallOncePerStart(t *testing.T) {
	root := t.TempDir()
	configPath := filepath.Join(root, "config.json")
	value := webTestIntent()
	value.Main.Enabled = true
	if _, err := linuxplatform.SavedStore(configPath, filepath.Join(root, "state")).Save(value, ""); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(root, "nft.log")
	nftPath := filepath.Join(root, "nft")
	nftScript := "#!/bin/sh\necho \"$*\" >> '" + logPath + "'\n[ \"$1\" = -j ] && printf '%s' '{\"nftables\":[]}'\nexit 0\n"
	if err := os.WriteFile(nftPath, []byte(nftScript), 0o700); err != nil {
		t.Fatal(err)
	}
	// sing-box removes itself after the configuration check, so the final
	// exec fails and returns here instead of replacing the test process.
	singBoxPath := filepath.Join(root, "sing-box")
	singBoxScript := "#!/bin/sh\ncase \"$1\" in\nversion) printf 'sing-box version 1.14.0-rc.1\\nTags: with_quic,with_utls\\n' ;;\ncheck) rm -f \"$0\" ;;\nesac\n"
	if err := os.WriteFile(singBoxPath, []byte(singBoxScript), 0o700); err != nil {
		t.Fatal(err)
	}
	args := []string{
		"-config", configPath,
		"-run-dir", filepath.Join(root, "run"),
		"-state-dir", filepath.Join(root, "state"),
		"-nft", nftPath,
		"-sing-box", singBoxPath,
	}
	loads := func() int {
		log, err := os.ReadFile(logPath)
		if err != nil {
			t.Fatal(err)
		}
		count := 0
		for _, line := range strings.Split(string(log), "\n") {
			if strings.HasPrefix(line, "-f ") {
				count++
			}
		}
		return count
	}

	if err := runService(args); !errors.Is(err, syscall.ENOENT) {
		t.Fatalf("cold start did not reach the sing-box exec: %v", err)
	}
	if count := loads(); count != 1 {
		t.Fatalf("cold start loaded the nftables shim %d times", count)
	}
	if err := runService(args); !errors.Is(err, syscall.ENOENT) {
		t.Fatalf("restart did not reach the sing-box exec: %v", err)
	}
	if count := loads(); count != 2 {
		t.Fatalf("restart of the current generation did not reload the nftables shim once: %d loads in total", count)
	}
}

func TestGeoCatalogLoadsPackageManifest(t *testing.T) {
	root := t.TempDir()
	seedDirectory := writeWebSeed(t, root)
	if err := runGeoCatalog([]string{"-kind", "geosite", "-seed-dir", seedDirectory}); err != nil {
		t.Fatalf("geo-catalog did not use the package manifest: %v", err)
	}
}

func webTestIntent() model.Intent {
	return model.Intent{
		Main:        model.Main{ID: "main", SchemaVersion: model.SchemaVersion, Enabled: false, LogLevel: "warn", ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/"},
		Bootstrap:   model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Routes:      []model.Route{{ID: "direct", Enabled: true, Kind: "direct"}},
		DNSProfiles: []model.DNSProfile{{ID: "dns", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "dns", Route: "direct"}},
	}
}

func writeWebSeed(t *testing.T, root string) string {
	t.Helper()
	seedDir := filepath.Join(root, "geodata-seed")
	rulesDir := filepath.Join(seedDir, "rules")
	if err := os.MkdirAll(rulesDir, 0o755); err != nil {
		t.Fatal(err)
	}
	payload := []byte("stub-srs")
	srsPath := filepath.Join(rulesDir, "steer-geosite-cn.srs")
	if err := os.WriteFile(srsPath, payload, 0o644); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(payload)
	manifest := geodata.Manifest{
		SchemaVersion: geodata.ManifestSchemaVersion,
		Upstream:      geodata.UpstreamIdentity{Repository: geodata.UpstreamRepository, Version: "test", GeoSiteSHA256: strings.Repeat("a", 64), GeoIPSHA256: strings.Repeat("b", 64)},
		Tools:         geodata.ToolIdentity{GeoViewRef: geodata.GeoViewCommit, SingBoxVersion: "1.14.0"},
		Rules:         []geodata.Rule{{Kind: "geosite", Category: "cn", Tag: "steer-geosite-cn", Path: "rules/steer-geosite-cn.srs", SHA256: hex.EncodeToString(sum[:]), Size: int64(len(payload))}},
	}
	raw, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(seedDir, "manifest.json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}
	return seedDir
}
