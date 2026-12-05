// SPDX-License-Identifier: GPL-3.0-or-later
package openwrt

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

const minimalConfig = `
config steer 'main'
	option schema_version '10'
	option enabled '1'
	option log_level 'warn'
	option probe_direct 'https://www.baidu.com/'
	option probe_proxy 'https://www.google.com/generate_204'
	option speedtest_proxy 'https://speed.cloudflare.com/__down?bytes=1000000'

config bootstrap 'bootstrap'
	option protocol 'udp'
	option server '1.1.1.1'
	option server_port '53'
	option strategy 'prefer_ipv4'

config route 'direct'
	option kind 'direct'

config dns_profile 'direct_dns'
	option protocol 'udp'
	option server '1.1.1.1'
	option server_port '53'

config rule 'default'
	option default '1'
	option dns_profile 'direct_dns'
	option route 'direct'
`

func TestDecodeCanonicalIntent(t *testing.T) {
	intent, err := Decode(strings.NewReader(minimalConfig))
	if err != nil {
		t.Fatal(err)
	}
	if intent.Main.SchemaVersion != model.SchemaVersion || !intent.Main.Enabled || intent.Main.ProbeDirectURL != "https://www.baidu.com/" {
		t.Fatalf("unexpected main: %#v", intent.Main)
	}
	if validation := model.Validate(intent); !validation.OK {
		t.Fatalf("decoded intent is invalid: %#v", validation.Errors)
	}
}

func TestDecodeTUICALPNList(t *testing.T) {
	config := minimalConfig + `
config node 'tuic'
	option enabled '1'
	option type 'tuic'
	option server 'example.com'
	option server_port '443'
	option uuid '00000000-0000-4000-8000-000000000001'
	option tls_server_name 'example.com'
	list alpn 'h3'
	list alpn 'h2'
`
	intent, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatal(err)
	}
	if len(intent.Nodes) != 1 || !reflect.DeepEqual(intent.Nodes[0].ALPN, []string{"h3", "h2"}) {
		t.Fatalf("TUIC ALPN list did not survive UCI decode: %#v", intent.Nodes)
	}
	if validation := model.Validate(intent); !validation.OK {
		t.Fatalf("decoded TUIC ALPN node is invalid: %#v", validation.Errors)
	}
}

func TestDecodeRealUCIExportWithMultilinePrivateKey(t *testing.T) {
	configPath := filepath.Join("..", "..", "..", "..", "tests", "fixtures", "multiline-private-key-valid", "steer")
	content, err := os.ReadFile(configPath)
	if err != nil {
		t.Fatal(err)
	}
	intent, err := DecodeBytes(content)
	if err != nil {
		t.Fatal(err)
	}
	want := "-----BEGIN OPENSSH PRIVATE KEY-----\nowner's line\nline two\n-----END OPENSSH PRIVATE KEY-----\n"
	if len(intent.Nodes) != 1 || intent.Nodes[0].PrivateKey != want {
		t.Fatalf("multiline private key did not survive UCI export decoding: %#v", intent.Nodes)
	}
	if validation := model.Validate(intent); !validation.OK {
		t.Fatalf("multiline private-key candidate failed validation: %#v", validation.Errors)
	}
}

func TestDecodedUCIDNSProfileOptionsRemainSubjectToSemanticValidation(t *testing.T) {
	config := strings.Replace(minimalConfig, "option server_port '53'\n\nconfig rule", "option server_port '53'\n\toption tls_server_name 'stale.example'\n\toption path '/dns-query'\n\toption insecure '1'\n\nconfig rule", 1)
	intent, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatal(err)
	}
	validation := model.Validate(intent)
	for _, option := range []string{"tls_server_name", "path", "insecure"} {
		found := false
		for _, issue := range validation.Errors {
			if issue.Code == "UNSUPPORTED_DNS_OPTION" && issue.Option == option {
				found = true
				break
			}
		}
		if !found {
			t.Fatalf("raw UCI retained unsupported %q without a stable error: %#v", option, validation.Errors)
		}
	}
}

func TestDecodePackagedFreshDefaults(t *testing.T) {
	configPath := filepath.Join("..", "..", "..", "..", "steer", "files", "etc", "config", "steer")
	config, err := os.ReadFile(configPath)
	if err != nil {
		t.Fatal(err)
	}
	value, err := DecodeBytes(config)
	if err != nil {
		t.Fatal(err)
	}
	wantRoutes := []model.Route{
		{ID: "direct", Enabled: true, Kind: "direct"},
		{ID: "block", Enabled: false, Kind: "block"},
	}
	if !reflect.DeepEqual(value.Routes, wantRoutes) {
		t.Fatalf("packaged fresh routes changed: %#v", value.Routes)
	}
	if validation := model.Validate(value); !validation.OK {
		t.Fatalf("packaged fresh defaults are invalid: %#v", validation.Errors)
	}
}

func TestDecodeSubscriptionConfiguration(t *testing.T) {
	config := minimalConfig + `
config subscription 'example'
	option enabled '1'
	option name 'Example'
	option url 'https://example.com/nodes'
	option update_interval '6h'
`
	intent, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatal(err)
	}
	if len(intent.Subscriptions) != 1 || intent.Subscriptions[0].URL != "https://example.com/nodes" {
		t.Fatalf("unexpected subscriptions: %#v", intent.Subscriptions)
	}
	if validation := model.Validate(intent); !validation.OK {
		t.Fatalf("decoded subscription is invalid: %#v", validation.Errors)
	}
}

func TestDecodeRejectsImplementationAndLegacyFields(t *testing.T) {
	for _, field := range []string{"router_proxy", "tproxy_port", "response_mode", "outbound"} {
		config := minimalConfig
		switch field {
		case "response_mode":
			config = strings.Replace(config, "option protocol 'udp'\n\toption server '1.1.1.1'", "option protocol 'udp'\n\toption response_mode 'fastest-ip'\n\toption server '1.1.1.1'", 1)
		case "outbound":
			config = strings.Replace(config, "option route 'direct'", "option outbound 'direct'", 1)
		default:
			config = strings.Replace(config, "option log_level 'warn'", "option log_level 'warn'\n\toption "+field+" '1'", 1)
		}
		if _, err := Decode(strings.NewReader(config)); err == nil {
			t.Fatalf("legacy field %s was accepted", field)
		}
	}
}

func TestDecodeRejectsWrongScalarShape(t *testing.T) {
	config := strings.Replace(minimalConfig, "option log_level 'warn'", "option managed_zone 'lan'\n\toption log_level 'warn'", 1)
	if _, err := Decode(strings.NewReader(config)); err == nil {
		t.Fatal("removed managed_zone option must be rejected")
	}
}

func TestDecodeRouteDetour(t *testing.T) {
	config := strings.Replace(minimalConfig, "config route 'direct'", `config node 'front_node'
	option type 'socks'
	option server '192.0.2.10'
	option server_port '1080'

config node 'exit_node'
	option type 'socks'
	option server '192.0.2.11'
	option server_port '1080'

config route 'front'
	option kind 'single'
	option node 'front_node'

config route 'exit'
	option kind 'single'
	option node 'exit_node'
	option detour 'front'

config route 'direct'`, 1)
	intent, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatal(err)
	}
	if len(intent.Routes) != 3 || intent.Routes[1].ID != "exit" || intent.Routes[1].Detour != "front" {
		t.Fatalf("route detour was not decoded: %#v", intent.Routes)
	}
}

func TestDecodeRejectsProbeListsInSchemaSeven(t *testing.T) {
	config := strings.Replace(minimalConfig, "option probe_direct 'https://www.baidu.com/'", "list probe_direct 'https://www.baidu.com/'", 1)
	if _, err := Decode(strings.NewReader(config)); err == nil || !strings.Contains(err.Error(), "must use option") {
		t.Fatalf("schema 7 probe list was accepted: %v", err)
	}
}

func TestDecodeRejectsCanonicalIDThatOpenWrtUCICannotAddress(t *testing.T) {
	config := strings.Replace(minimalConfig, "config route 'direct'", "config route 'direct-route'", 1)
	if _, err := Decode(strings.NewReader(config)); err == nil || !strings.Contains(err.Error(), "invalid Steer section ID") {
		t.Fatalf("hyphenated OpenWrt UCI ID was accepted: %v", err)
	}
}

func TestDecodeVNextBypassAndInterface(t *testing.T) {
	extra := strings.Join([]string{
		"option log_level 'warn'",
		"\toption default_interface 'eth1'",
		"\toption bypass_geoip_cn '1'",
		"\tlist bypass_iface 'docker0'",
		"\tlist bypass_source_cidr '172.18.0.0/16'",
		"\tlist bypass_ipv6_suffix '::42:acff:fe11:10'",
		"\tlist bypass_port '51413'",
		"\tlist bypass_port_range '30000:31000'",
		"\tlist proxy_override_ip '1.1.1.1'",
	}, "\n")
	config := strings.Replace(minimalConfig, "option log_level 'warn'", extra, 1)
	value, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatalf("decode failed: %v", err)
	}
	if value.Main.DefaultInterface != "eth1" || !value.Main.Bypass.GeoIPCN ||
		len(value.Main.Bypass.Interfaces) != 1 || value.Main.Bypass.Interfaces[0] != "docker0" ||
		len(value.Main.Bypass.IPv6Suffixes) != 1 || value.Main.Bypass.IPv6Suffixes[0] != "::42:acff:fe11:10" ||
		len(value.Main.Bypass.Ports) != 1 || value.Main.Bypass.Ports[0] != 51413 ||
		len(value.Main.Bypass.PortRanges) != 1 || value.Main.Bypass.PortRanges[0] != "30000:31000" {
		t.Fatalf("unexpected decoded bypass/interface: %#v", value.Main)
	}
}

func TestDecodeNodeDomainStrategy(t *testing.T) {
	nodes := `
config node 'osa'
	option type 'socks'
	option server 'osa.example'
	option server_port '1080'
	option domain_strategy 'prefer_ipv4'

config node 'lax'
	option type 'socks'
	option server 'lax.example'
	option server_port '1080'
`
	value, err := Decode(strings.NewReader(minimalConfig + nodes))
	if err != nil {
		t.Fatal(err)
	}
	if len(value.Nodes) != 2 || value.Nodes[0].DomainStrategy != "prefer_ipv4" || value.Nodes[1].DomainStrategy != "" {
		t.Fatalf("UCI domain_strategy was not decoded: %#v", value.Nodes)
	}
	if validation := model.Validate(value); !validation.OK {
		t.Fatalf("decoded domain strategy is invalid: %#v", validation.Errors)
	}
	var encoded bytes.Buffer
	if err := model.EncodeJSON(&encoded, value); err != nil {
		t.Fatal(err)
	}
	if strings.Count(encoded.String(), `"domain_strategy"`) != 1 {
		t.Fatalf("Canonical JSON must carry domain_strategy only where UCI sets it: %s", encoded.String())
	}
	decoded, err := model.DecodeJSON(&encoded)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(decoded.Nodes, value.Nodes) {
		t.Fatalf("UCI nodes changed through Canonical JSON: %#v", decoded.Nodes)
	}

	invalid, err := Decode(strings.NewReader(minimalConfig + strings.Replace(nodes, "'prefer_ipv4'", "'ipv4'", 1)))
	if err != nil {
		t.Fatal(err)
	}
	if validation := model.Validate(invalid); validation.OK || validation.Errors[0].Code != "INVALID_DOMAIN_STRATEGY" || validation.Errors[0].Option != "domain_strategy" {
		t.Fatalf("invalid UCI domain_strategy was accepted: %#v", validation.Errors)
	}
	list := strings.Replace(nodes, "option domain_strategy", "list domain_strategy", 1)
	if _, err := Decode(strings.NewReader(minimalConfig + list)); err == nil || !strings.Contains(err.Error(), "must use option") {
		t.Fatalf("domain_strategy list was accepted: %v", err)
	}
}

func TestDecodeRouteUDPNodesList(t *testing.T) {
	config := strings.Replace(minimalConfig, "config route 'direct'", `config node 'n1'
	option type 'socks'
	option server '192.0.2.10'
	option server_port '1080'

config node 'n2'
	option type 'socks'
	option server '192.0.2.11'
	option server_port '1080'

config route 'pool'
	option kind 'single'
	list nodes 'n1'
	list nodes 'n2'
	list udp_nodes 'n1'
	list udp_nodes 'n2'

config route 'direct'`, 1)
	intent, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatal(err)
	}
	if len(intent.Routes) != 2 || !reflect.DeepEqual(intent.Routes[0].Nodes, []string{"n1", "n2"}) || !reflect.DeepEqual(intent.Routes[0].UDPNodes, []string{"n1", "n2"}) {
		t.Fatalf("udp_nodes list did not survive UCI decode: %#v", intent.Routes)
	}
	if validation := model.Validate(intent); !validation.OK {
		t.Fatalf("decoded udp_nodes route failed validation: %#v", validation.Errors)
	}

	asOption := strings.Replace(config, "list udp_nodes 'n1'\n\tlist udp_nodes 'n2'", "option udp_nodes 'n1'", 1)
	if _, err := Decode(strings.NewReader(asOption)); err == nil || !strings.Contains(err.Error(), "must use list") {
		t.Fatalf("option udp_nodes was accepted instead of list: %v", err)
	}
}

func TestDecodeRulePortRange(t *testing.T) {
	config := strings.Replace(minimalConfig, "config rule 'default'", `config rule 'fh4'
	option dns_profile 'direct_dns'
	option route 'direct'
	list network 'udp'
	list port '3075'
	list port_range '30000:31000'

config rule 'default'`, 1)
	intent, err := Decode(strings.NewReader(config))
	if err != nil {
		t.Fatal(err)
	}
	if len(intent.Rules) != 2 || !reflect.DeepEqual(intent.Rules[0].Port, []int{3075}) || !reflect.DeepEqual(intent.Rules[0].PortRange, []string{"30000:31000"}) {
		t.Fatalf("rule port_range did not survive UCI decode: %#v", intent.Rules)
	}
	if validation := model.Validate(intent); !validation.OK {
		t.Fatalf("decoded rule port_range failed validation: %#v", validation.Errors)
	}

	asOption := strings.Replace(config, "list port_range '30000:31000'", "option port_range '30000:31000'", 1)
	if _, err := Decode(strings.NewReader(asOption)); err == nil || !strings.Contains(err.Error(), "must use list") {
		t.Fatalf("option port_range was accepted instead of list: %v", err)
	}
}
