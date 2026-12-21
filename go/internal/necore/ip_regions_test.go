// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"bytes"
	"context"
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"github.com/gsh20040816/steer/go/internal/geodata"
	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
)

func TestRegistrationIndex(t *testing.T) {
	data := registrationIndex()
	if len(data) < 8+100000*recordWidth {
		t.Fatal("empty or incomplete offline index")
	}
	for offset := 8; offset < len(data); offset += recordWidth {
		row := data[offset : offset+recordWidth]
		if bytes.Compare(row[:16], row[16:32]) > 0 || offset > 8 && bytes.Compare(data[offset-18:offset-2], row[:16]) >= 0 {
			t.Fatal("invalid or overlapping range", offset)
		}
	}
	for address, want := range map[string]string{"8.8.8.8": "US", "1.1.1.0": "AU", "1.1.1.255": "AU", "2001:4860:4860::8888": "US", "192.168.1.1": "", "2001:db8::1": ""} {
		if got := registeredCountry(data, netip.MustParseAddr(address)); got != want {
			t.Errorf("%s: got %s, want %s", address, got, want)
		}
	}
}

func TestRegionIgnoresSpecialAddressesAndDomains(t *testing.T) {
	invalid := []string{"", "localhost", "example.test", "8.8.8.8:53", "0.0.0.0", "127.0.0.1", "10.0.2.1", "192.168.1.255", "100.65.2.1", "198.18.0.1", "203.0.113.99", "224.0.0.1", "255.255.255.255", "fe80::1%en0", "::ffff:10.0.0.1", "::1", "fc00::42", "ff02::1", "2001:db8::1", "64:ff9b::808:808"}
	for _, ip := range invalid {
		if geographicIP(ip).IsValid() {
			t.Errorf("accepted %q", ip)
		}
	}
	if !lookupIPRegions(EnvironmentPaths{}, invalid).OK || lookupIPRegions(EnvironmentPaths{}, []string{"8.8.8.8"}).OK || lookupIPRegions(EnvironmentPaths{}, make([]string, 4097)).OK {
		t.Fatal("lookup should be bounded and only need a seed for public IPs")
	}
}

func TestIPRegionsLocalOnly(t *testing.T) {
	root := t.TempDir()
	if err := os.Mkdir(filepath.Join(root, "rules"), 0700); err != nil {
		t.Fatal(err)
	}
	manifest := geodata.Manifest{SchemaVersion: 1}
	for code, cidrs := range map[string][]string{
		"gb":      {"8.8.8.8/32", "9.9.9.9/32"},
		"us":      {"2001:4860::/32", "9.9.9.9/32"},
		"google":  {"8.8.8.0/24"},
		"private": {"10.0.0.0/8"},
	} {
		var buf bytes.Buffer
		rules := option.PlainRuleSet{Rules: []option.HeadlessRule{{Type: C.RuleTypeDefault, DefaultOptions: option.DefaultHeadlessRule{IPCIDR: cidrs}}}}
		if err := srs.Write(&buf, rules, C.RuleSetVersionCurrent); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "rules", "steer-geoip-"+code+".srs"), buf.Bytes(), 0600); err != nil {
			t.Fatal(err)
		}
		manifest.Rules = append(manifest.Rules, geodata.Rule{Kind: "geoip", Category: code})
	}
	lookup := func() ipRegionResult {
		req := OperationRequest{Operation: "ip-regions", Paths: EnvironmentPaths{GeoDataDirectory: root},
			Addresses: []string{"8.8.8.8", "8.8.8.8", "::ffff:8.8.8.8", "2001:4860:4860::8888", "9.9.9.9", "8.8.4.4", "10.0.0.1", "host.test"}}
		resp := HandleOperation(context.Background(), req)
		var result ipRegionResult
		if !resp.OK || json.Unmarshal(resp.Payload, &result) != nil {
			t.Fatal(resp.Error)
		}
		return result
	}
	for _, version := range []string{"v1", "new seed"} {
		manifest.Upstream.Version = version
		data, err := json.Marshal(manifest)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "manifest.json"), data, 0600); err != nil {
			t.Fatal(err)
		}
		got := lookup()
		if got.GeoVersion != version || len(got.RegistryDate) != 8 || len(got.Regions) != 3 ||
			got.Regions["8.8.8.8"] != (ipRegion{"GB", "US"}) || got.Regions["::ffff:8.8.8.8"] != got.Regions["8.8.8.8"] ||
			got.Regions["2001:4860:4860::8888"] != (ipRegion{"US", "US"}) {
			t.Fatal(got)
		}
	}
}
