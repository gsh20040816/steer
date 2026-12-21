// SPDX-License-Identifier: GPL-3.0-or-later

// Package openwrt contains the OpenWrt-specific UCI adapter. It is the only
// package that knows the public UCI section and option names.
package openwrt

import (
	"bytes"
	"fmt"
	"io"
	"strconv"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/platform/openwrt/uci"
)

func DecodeBytes(config []byte) (model.Intent, error) {
	return Decode(bytes.NewReader(config))
}

var optionNames = map[string]map[string]bool{
	"steer":        set("schema_version", "enabled", "log_level", "probe_direct", "probe_proxy", "speedtest_proxy", "dns_cache_capacity", "dns_cache_persist", "dns_optimistic_cache", "direct_bypass", "default_interface", "infra_domain", "bypass_geoip_cn", "bypass_iface", "bypass_source_cidr", "bypass_dest_cidr", "bypass_ipv6_suffix", "bypass_port", "bypass_port_range", "proxy_override_ip"),
	"bootstrap":    set("protocol", "server", "server_port", "strategy"),
	"node":         set("enabled", "name", "type", "server", "server_port", "domain_strategy", "uuid", "username", "flow", "packet_encoding", "password", "method", "plugin", "plugin_options", "security", "alter_id", "version", "network", "transport", "transport_path", "transport_host", "service_name", "congestion_control", "udp_relay_mode", "udp_over_stream", "zero_rtt_handshake", "heartbeat", "quic", "quic_congestion_control", "insecure_concurrency", "private_key", "host_key", "executable_path", "data_directory", "host_key_algorithms", "server_ports", "extra_args", "alpn", "hop_interval", "obfs_type", "obfs_password", "up_mbps", "down_mbps", "tls_server_name", "insecure", "reality_public_key", "reality_short_id", "utls_fingerprint", "source_subscription", "source_fingerprint", "pinned_stale"),
	"subscription": set("enabled", "name", "url", "mode", "update_interval"),
	"route":        set("enabled", "name", "kind", "node", "nodes", "udp_node", "udp_nodes", "detour", "source_subscription"),
	"dns_profile":  set("enabled", "name", "protocol", "server", "server_port", "query_route", "domain_strategy", "tls_server_name", "path", "insecure", "source_subscription"),
	"local_proxy":  set("enabled", "name", "protocol", "listen", "listen_port", "username", "password"),
	"rule_set":     set("enabled", "name", "format", "url", "detour", "update_interval", "source_subscription"),
	"rule":         set("enabled", "default", "name", "dns_profile", "route", "source_subscription", "inbound", "rule_set", "domain_match", "ip_match", "source_ip_cidr", "source_mac_address", "network", "protocol", "port", "port_range"),
}

var listNames = map[string]map[string]bool{
	"steer": set("infra_domain", "bypass_iface", "bypass_source_cidr", "bypass_dest_cidr", "bypass_ipv6_suffix", "bypass_port", "bypass_port_range", "proxy_override_ip"),
	"node":  set("server_ports", "host_key_algorithms", "extra_args", "alpn"),
	"route": set("nodes", "udp_nodes"),
	"rule":  set("inbound", "rule_set", "domain_match", "ip_match", "source_ip_cidr", "source_mac_address", "network", "protocol", "port", "port_range"),
}

func set(values ...string) map[string]bool {
	result := make(map[string]bool, len(values))
	for _, value := range values {
		result[value] = true
	}
	return result
}

func Decode(r io.Reader) (model.Intent, error) {
	document, err := uci.Parse(r)
	if err != nil {
		return model.Intent{}, err
	}
	return decodeDocument(document)
}

func decodeDocument(document uci.Document) (model.Intent, error) {
	var intent model.Intent
	var err error
	mainCount, bootstrapCount := 0, 0
	for _, section := range document.Sections {
		known, exists := optionNames[section.Type]
		if !exists {
			return model.Intent{}, fmt.Errorf("UCI line %d: unsupported section type %q", section.Line, section.Type)
		}
		for key := range section.Options {
			if !known[key] {
				return model.Intent{}, fmt.Errorf("UCI line %d: unknown option %q in %s %q", section.Line, key, section.Type, section.ID)
			}
			if listNames[section.Type][key] {
				return model.Intent{}, fmt.Errorf("UCI line %d: %s.%s must use list", section.Line, section.ID, key)
			}
		}
		for key := range section.Lists {
			if !known[key] {
				return model.Intent{}, fmt.Errorf("UCI line %d: unknown list %q in %s %q", section.Line, key, section.Type, section.ID)
			}
			if !listNames[section.Type][key] {
				return model.Intent{}, fmt.Errorf("UCI line %d: %s.%s must use option", section.Line, section.ID, key)
			}
		}

		switch section.Type {
		case "steer":
			mainCount++
			intent.Main, err = decodeMain(section)
		case "bootstrap":
			bootstrapCount++
			intent.Bootstrap, err = decodeBootstrap(section)
		case "node":
			var value model.Node
			value, err = decodeNode(section)
			intent.Nodes = append(intent.Nodes, value)
		case "subscription":
			var value model.Subscription
			value, err = decodeSubscription(section)
			intent.Subscriptions = append(intent.Subscriptions, value)
		case "route":
			var value model.Route
			value, err = decodeRoute(section)
			intent.Routes = append(intent.Routes, value)
		case "dns_profile":
			var value model.DNSProfile
			value, err = decodeDNSProfile(section)
			intent.DNSProfiles = append(intent.DNSProfiles, value)
		case "local_proxy":
			var value model.LocalProxy
			value, err = decodeLocalProxy(section)
			intent.LocalProxies = append(intent.LocalProxies, value)
		case "rule_set":
			var value model.RuleSet
			value, err = decodeRuleSet(section)
			intent.RuleSets = append(intent.RuleSets, value)
		case "rule":
			var value model.Rule
			value, err = decodeRule(section)
			intent.Rules = append(intent.Rules, value)
		}
		if err != nil {
			return model.Intent{}, fmt.Errorf("UCI line %d (%s %q): %w", section.Line, section.Type, section.ID, err)
		}
	}
	if mainCount != 1 {
		return model.Intent{}, fmt.Errorf("configuration requires exactly one steer section, found %d", mainCount)
	}
	if bootstrapCount != 1 {
		return model.Intent{}, fmt.Errorf("configuration requires exactly one bootstrap section, found %d", bootstrapCount)
	}
	return intent, nil
}

func decodeMain(s uci.Section) (model.Main, error) {
	schema, err := integer(s, "schema_version", true)
	if err != nil {
		return model.Main{}, err
	}
	enabled, err := boolean(s, "enabled", false)
	if err != nil {
		return model.Main{}, err
	}
	capacity, err := integer(s, "dns_cache_capacity", false)
	if err != nil {
		return model.Main{}, err
	}
	persist, err := boolean(s, "dns_cache_persist", false)
	if err != nil {
		return model.Main{}, err
	}
	optimistic, err := boolean(s, "dns_optimistic_cache", false)
	if err != nil {
		return model.Main{}, err
	}
	geoIPCN, err := boolean(s, "bypass_geoip_cn", false)
	if err != nil {
		return model.Main{}, err
	}
	bypassPorts := make([]int, 0, len(s.Lists["bypass_port"]))
	for _, raw := range s.Lists["bypass_port"] {
		parsed, parseErr := strconv.Atoi(raw)
		if parseErr != nil {
			return model.Main{}, fmt.Errorf("bypass_port must be an integer: %q", raw)
		}
		bypassPorts = append(bypassPorts, parsed)
	}
	return model.Main{ID: s.ID, SchemaVersion: schema, Enabled: enabled,
		LogLevel:          value(s, "log_level", "warn"),
		ProbeDirectURL:    s.Options["probe_direct"],
		ProbeProxyURL:     s.Options["probe_proxy"],
		SpeedtestProxyURL: s.Options["speedtest_proxy"],
		DNSCacheCapacity:  capacity, DNSCachePersist: persist,
		DNSOptimisticCache: optimistic,
		DefaultInterface:   s.Options["default_interface"],
		InfraDomains:       clone(s.Lists["infra_domain"]),
		Bypass: model.Bypass{
			GeoIPCN:          geoIPCN,
			Interfaces:       clone(s.Lists["bypass_iface"]),
			SourceCIDRs:      clone(s.Lists["bypass_source_cidr"]),
			DestCIDRs:        clone(s.Lists["bypass_dest_cidr"]),
			IPv6Suffixes:     clone(s.Lists["bypass_ipv6_suffix"]),
			Ports:            bypassPorts,
			PortRanges:       clone(s.Lists["bypass_port_range"]),
			ProxyOverrideIPs: clone(s.Lists["proxy_override_ip"]),
		}}, nil
}

func decodeBootstrap(s uci.Section) (model.Bootstrap, error) {
	port, err := integer(s, "server_port", true)
	if err != nil {
		return model.Bootstrap{}, err
	}
	return model.Bootstrap{ID: s.ID, Protocol: s.Options["protocol"], Server: s.Options["server"], ServerPort: port, Strategy: s.Options["strategy"]}, nil
}

func decodeNode(s uci.Section) (model.Node, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.Node{}, err
	}
	port, err := integer(s, "server_port", false)
	if err != nil {
		return model.Node{}, err
	}
	up, err := integer(s, "up_mbps", false)
	if err != nil {
		return model.Node{}, err
	}
	down, err := integer(s, "down_mbps", false)
	if err != nil {
		return model.Node{}, err
	}
	alterID, err := integer(s, "alter_id", false)
	if err != nil {
		return model.Node{}, err
	}
	version, err := integer(s, "version", false)
	if err != nil {
		return model.Node{}, err
	}
	insecureConcurrency, err := integer(s, "insecure_concurrency", false)
	if err != nil {
		return model.Node{}, err
	}
	udpOverStream, err := boolean(s, "udp_over_stream", false)
	if err != nil {
		return model.Node{}, err
	}
	zeroRTT, err := boolean(s, "zero_rtt_handshake", false)
	if err != nil {
		return model.Node{}, err
	}
	quic, err := boolean(s, "quic", false)
	if err != nil {
		return model.Node{}, err
	}
	insecure, err := boolean(s, "insecure", false)
	if err != nil {
		return model.Node{}, err
	}
	pinnedStale, err := boolean(s, "pinned_stale", false)
	if err != nil {
		return model.Node{}, err
	}
	return model.Node{ID: s.ID, Enabled: enabled, Name: s.Options["name"], Type: s.Options["type"], Server: s.Options["server"], ServerPort: port, DomainStrategy: s.Options["domain_strategy"],
		NodeCredentials: model.NodeCredentials{UUID: s.Options["uuid"], Username: s.Options["username"], Password: s.Options["password"], PrivateKey: s.Options["private_key"], HostKey: s.Options["host_key"], HostKeyAlgorithms: clone(s.Lists["host_key_algorithms"])},
		NodeTransport:   model.NodeTransport{Network: s.Options["network"], Transport: s.Options["transport"], TransportPath: s.Options["transport_path"], TransportHost: s.Options["transport_host"], ServiceName: s.Options["service_name"], Flow: s.Options["flow"], PacketEncoding: s.Options["packet_encoding"]},
		NodeProtocol:    model.NodeProtocol{Method: s.Options["method"], Plugin: s.Options["plugin"], PluginOptions: s.Options["plugin_options"], Security: s.Options["security"], AlterID: alterID, Version: version, CongestionControl: s.Options["congestion_control"], UDPRelayMode: s.Options["udp_relay_mode"], UDPOverStream: udpOverStream, ZeroRTTHandshake: zeroRTT, Heartbeat: s.Options["heartbeat"], QUIC: quic, QUICCongestionControl: s.Options["quic_congestion_control"], InsecureConcurrency: insecureConcurrency, ExtraArgs: clone(s.Lists["extra_args"]), DataDirectory: s.Options["data_directory"], ServerPorts: clone(s.Lists["server_ports"]), HopInterval: s.Options["hop_interval"], ObfsType: s.Options["obfs_type"], ObfsPassword: s.Options["obfs_password"], UpMbps: up, DownMbps: down, ExecutablePath: s.Options["executable_path"]},
		NodeTLS:         model.NodeTLS{TLSServerName: s.Options["tls_server_name"], ALPN: clone(s.Lists["alpn"]), Insecure: insecure, RealityPublicKey: s.Options["reality_public_key"], RealityShortID: s.Options["reality_short_id"], UTLSFingerprint: s.Options["utls_fingerprint"]},
		NodeSource:      model.NodeSource{SourceSubscription: s.Options["source_subscription"], SourceFingerprint: s.Options["source_fingerprint"], PinnedStale: pinnedStale}}, nil
}

func decodeSubscription(s uci.Section) (model.Subscription, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.Subscription{}, err
	}
	return model.Subscription{
		ID: s.ID, Enabled: enabled, Name: s.Options["name"], URL: s.Options["url"],
		Mode: s.Options["mode"], UpdateInterval: s.Options["update_interval"],
	}, nil
}

func decodeRoute(s uci.Section) (model.Route, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.Route{}, err
	}
	return model.Route{
		ID: s.ID, Enabled: enabled, Name: s.Options["name"], Kind: s.Options["kind"],
		Node: s.Options["node"], Nodes: clone(s.Lists["nodes"]), UDPNode: s.Options["udp_node"], UDPNodes: clone(s.Lists["udp_nodes"]),
		Selection: s.Options["selection"], Detour: s.Options["detour"], SourceSubscription: s.Options["source_subscription"],
	}, nil
}

func decodeDNSProfile(s uci.Section) (model.DNSProfile, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.DNSProfile{}, err
	}
	port, err := integer(s, "server_port", false)
	if err != nil {
		return model.DNSProfile{}, err
	}
	insecure, err := boolean(s, "insecure", false)
	if err != nil {
		return model.DNSProfile{}, err
	}
	return model.DNSProfile{
		ID: s.ID, Enabled: enabled, Name: s.Options["name"], Protocol: s.Options["protocol"], Server: s.Options["server"], ServerPort: port,
		QueryRoute: s.Options["query_route"], DomainStrategy: s.Options["domain_strategy"], TLSServerName: s.Options["tls_server_name"], Path: s.Options["path"], Insecure: insecure,
		SourceSubscription: s.Options["source_subscription"],
	}, nil
}

func decodeRuleSet(s uci.Section) (model.RuleSet, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.RuleSet{}, err
	}
	return model.RuleSet{
		ID:                 s.ID,
		Enabled:            enabled,
		Name:               s.Options["name"],
		Format:             s.Options["format"],
		URL:                s.Options["url"],
		Detour:             s.Options["detour"],
		UpdateInterval:     s.Options["update_interval"],
		SourceSubscription: s.Options["source_subscription"],
	}, nil
}

func decodeLocalProxy(s uci.Section) (model.LocalProxy, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.LocalProxy{}, err
	}
	port, err := integer(s, "listen_port", false)
	if err != nil {
		return model.LocalProxy{}, err
	}
	return model.LocalProxy{ID: s.ID, Enabled: enabled, Name: s.Options["name"], Protocol: s.Options["protocol"], Listen: s.Options["listen"], ListenPort: port,
		Username: s.Options["username"], Password: s.Options["password"]}, nil
}

func decodeRule(s uci.Section) (model.Rule, error) {
	enabled, err := booleanDefault(s, "enabled", true)
	if err != nil {
		return model.Rule{}, err
	}
	isDefault, err := boolean(s, "default", false)
	if err != nil {
		return model.Rule{}, err
	}
	ports := make([]int, 0, len(s.Lists["port"]))
	for _, raw := range s.Lists["port"] {
		parsed, parseErr := strconv.Atoi(raw)
		if parseErr != nil {
			return model.Rule{}, fmt.Errorf("port must be an integer: %q", raw)
		}
		ports = append(ports, parsed)
	}
	return model.Rule{
		ID: s.ID, Enabled: enabled, Default: isDefault, Name: s.Options["name"], DNSProfile: s.Options["dns_profile"], Route: s.Options["route"],
		Inbound: clone(s.Lists["inbound"]), RuleSet: clone(s.Lists["rule_set"]), DomainMatch: clone(s.Lists["domain_match"]), IPMatch: clone(s.Lists["ip_match"]),
		SourceIPCIDR: clone(s.Lists["source_ip_cidr"]), SourceMACAddress: clone(s.Lists["source_mac_address"]), Network: clone(s.Lists["network"]),
		Protocol: clone(s.Lists["protocol"]), Port: ports, PortRange: clone(s.Lists["port_range"]),
		SourceSubscription: s.Options["source_subscription"],
	}, nil
}

func integer(s uci.Section, key string, required bool) (int, error) {
	raw, exists := s.Options[key]
	if !exists || raw == "" {
		if required {
			return 0, fmt.Errorf("%s is required", key)
		}
		return 0, nil
	}
	parsed, err := strconv.Atoi(raw)
	if err != nil {
		return 0, fmt.Errorf("%s must be an integer: %q", key, raw)
	}
	return parsed, nil
}

func boolean(s uci.Section, key string, required bool) (bool, error) {
	if _, exists := s.Options[key]; !exists {
		if required {
			return false, fmt.Errorf("%s is required", key)
		}
		return false, nil
	}
	return booleanDefault(s, key, false)
}

func booleanDefault(s uci.Section, key string, fallback bool) (bool, error) {
	raw, exists := s.Options[key]
	if !exists {
		return fallback, nil
	}
	switch raw {
	case "1":
		return true, nil
	case "0":
		return false, nil
	default:
		return false, fmt.Errorf("%s must be 0 or 1: %q", key, raw)
	}
}

func value(s uci.Section, key, fallback string) string {
	if result, exists := s.Options[key]; exists {
		return result
	}
	return fallback
}

func clone(values []string) []string { return append([]string(nil), values...) }
