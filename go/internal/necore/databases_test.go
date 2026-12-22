// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/gsh20040816/steer/go/internal/geodata"
	"github.com/klauspost/compress/zstd"
	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
)

func TestRegistryReplacementAndFallback(t *testing.T) {
	const report = `2|nro|20991105|4|19821213|20991105|+0000
nro|*|ipv4|*|2|summary
arin|US|asn|1|1|20110101|assigned
arin|GB|ipv4|8.8.8.7|3|20110101|allocated
arin|GB|ipv4|8.8.8.10|1|20110101|assigned
arin|US|ipv6|2001:4860::|32|20110101|assigned
`
	root := t.TempDir()
	paths := EnvironmentPaths{StateDirectory: filepath.Join(root, "state")}
	path := filepath.Join(root, "stats")
	install := func(data string) OperationResponse {
		t.Helper()
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		return HandleOperation(context.Background(), OperationRequest{Operation: "database-install", Kind: "nro", Paths: paths, DownloadPath: path})
	}
	if got := install(report); !got.OK {
		t.Fatal(got.Error)
	}
	index, when := currentRegistry(paths.StateDirectory)
	if when == 0 || len(index) != 8+2*recordWidth {
		t.Fatal("missing update or adjacent ranges did not merge")
	}
	for raw, want := range map[string]string{"8.8.8.6": "", "8.8.8.7": "GB", "8.8.8.10": "GB", "8.8.8.11": "", "2001:4860:ffff:ffff:ffff:ffff:ffff:ffff": "US"} {
		if got := registeredCountry(index, netip.MustParseAddr(raw)); got != want {
			t.Fatalf("%s got %q, want %q", raw, got, want)
		}
	}
	for _, bad := range []string{"not a report", strings.Replace(report, "|4|", "|5|", 1), strings.Replace(report, "8.8.8.10", "8.8.8.9", 1), strings.Replace(report, "20991105", "20010101", 1)} {
		if install(bad).OK {
			t.Fatal("accepted invalid or older report")
		}
		next, updated := currentRegistry(paths.StateDirectory)
		if updated != when || !bytes.Equal(index, next) {
			t.Fatal("lost previous data")
		}
	}
	if err := os.WriteFile(filepath.Join(paths.StateDirectory, registryName), []byte("damaged"), 0600); err != nil {
		t.Fatal(err)
	}
	if got, updated := currentRegistry(paths.StateDirectory); updated != 0 || !bytes.Equal(got, registrationIndex()) {
		t.Fatal("damaged cache must fall back to embedded data")
	}
}

func testGeoArchive(t *testing.T, version, problem string) []byte {
	t.Helper()
	var archive bytes.Buffer
	w, err := zstd.NewWriter(&archive)
	if err != nil {
		t.Fatal(err)
	}
	tw := tar.NewWriter(w)
	add := func(name string, content []byte) {
		t.Helper()
		if err := tw.WriteHeader(&tar.Header{Name: name, Size: int64(len(content)), Mode: 0600}); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(content); err != nil {
			t.Fatal(err)
		}
	}
	manifest := geodata.Manifest{SchemaVersion: 1, Upstream: geodata.UpstreamIdentity{Repository: geodata.UpstreamRepository, Version: version}}
	for _, kind := range []string{"geoip", "geosite"} {
		var data bytes.Buffer
		var opts option.DefaultHeadlessRule
		if kind == "geoip" {
			opts.IPCIDR = []string{"8.8.8.0/24"}
		} else {
			opts.Domain = []string{"example.com"}
		}
		rules := option.PlainRuleSet{Rules: []option.HeadlessRule{{Type: C.RuleTypeDefault, DefaultOptions: opts}}}
		if err := srs.Write(&data, rules, C.RuleSetVersionCurrent); err != nil {
			t.Fatal(err)
		}
		tag := "steer-" + kind + "-us"
		name := "rules/" + tag + ".srs"
		manifest.Rules = append(manifest.Rules, geodata.Rule{Kind: kind, Category: "us", Tag: tag, Path: name, SHA256: fmt.Sprintf("%x", sha256.Sum256(data.Bytes())), Size: int64(data.Len())})
		if problem != "missing" || kind != "geosite" {
			add("./"+name, data.Bytes())
		}
	}
	if problem == "path" {
		add("../outside", []byte("unexpected"))
	}
	if problem == "checksum" {
		manifest.Rules[0].SHA256 = "bad"
	}
	serialized, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	add("./manifest.json", serialized)
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return archive.Bytes()
}

func TestLocalRuleDigestChangesAtSamePath(t *testing.T) {
	path := filepath.Join(t.TempDir(), "active.srs")
	doc := map[string]any{"route": map[string]any{"rule_set": []any{
		map[string]any{"type": "local", "path": path}, map[string]any{"type": "remote", "url": "https://example.org/rules"},
	}}}
	if _, err := localRuleDigests(doc); err == nil {
		t.Fatal("missing local data accepted")
	}
	previous := ""
	for _, value := range []string{"first", "second"} {
		if err := os.WriteFile(path, []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
		sums, err := localRuleDigests(doc)
		if err != nil || len(sums) != 1 || sums[path] == previous {
			t.Fatalf("local digest: %v %v", sums, err)
		}
		previous = sums[path]
	}
}

func TestGeoInstallPreservesPreviousVersion(t *testing.T) {
	root := t.TempDir()
	paths := EnvironmentPaths{ConfigPath: filepath.Join(root, "config.json"), StateDirectory: filepath.Join(root, "state"), RunDirectory: filepath.Join(root, "run"), GeoDataDirectory: filepath.Join(root, "geodata-seed")}
	archive := filepath.Join(root, "geo.tar.zst")
	install := func(version, problem string) OperationResponse {
		t.Helper()
		if err := os.WriteFile(archive, testGeoArchive(t, version, problem), 0600); err != nil {
			t.Fatal(err)
		}
		return installDatabase(paths, "geo", archive)
	}
	first := install("202612202206", "")
	var info databaseInfo
	if !first.OK || json.Unmarshal(first.Payload, &info) != nil || info.GeoIP != 1 || info.GeoSite != 1 || info.UpdatedAt == 0 {
		t.Fatalf("initial install %s %+v", first.Error, info)
	}
	if _, err := os.Stat(paths.ConfigPath); !os.IsNotExist(err) {
		t.Fatal("installation initialized config")
	}
	for _, problem := range []string{"checksum", "path", "missing"} {
		if install("202612212206", problem).OK {
			t.Fatal("accepted invalid release", problem)
		}
	}
	if install("202612192206", "").OK {
		t.Fatal("accepted older release")
	}
	if _, err := os.Stat(filepath.Join(root, "outside")); !os.IsNotExist(err) {
		t.Fatal("unexpected file outside stage")
	}
	config := strings.Replace(DefaultConfigSeedJSON, `"rules": [`, `"rules": [{"id":"r","enabled":true,"domain_match":["geosite:cn"],"route":"direct","dns_profile":"public"},`, 1)
	if err := os.WriteFile(paths.ConfigPath, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	if got := install("202612212206", ""); got.OK || !strings.Contains(got.Error, "已启用规则") {
		t.Fatal("missing saved category", got.Error)
	}
	got := databaseStatus(paths, "geo")
	if !got.OK || !bytes.Equal(got.Payload, first.Payload) {
		t.Fatal("failed update changed installed data")
	}
}
