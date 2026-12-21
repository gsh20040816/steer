// SPDX-License-Identifier: GPL-3.0-or-later

package openwrt

import (
	"fmt"
	"strconv"
	"strings"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/platform/openwrt/uci"
)

// EncodeUCI renders a Saved Intent configuration (without attached subscription
// nodes) into Steer's canonical OpenWrt UCI text representation.
func EncodeUCI(value model.Intent) ([]byte, error) {
	var b strings.Builder

	startSection := func(sectionType, id string) error {
		if !uci.IsIdentifier(id) {
			return fmt.Errorf("section %s ID %q is not a valid UCI identifier", sectionType, id)
		}
		if b.Len() > 0 {
			b.WriteByte('\n')
		}
		fmt.Fprintf(&b, "config %s '%s'\n", sectionType, id)
		return nil
	}
	optStr := func(key, val string) {
		if val == "" {
			return
		}
		fmt.Fprintf(&b, "\toption %s %s\n", key, quoteUCIValue(val))
	}
	optInt := func(key string, val int, includeZero bool) {
		if val == 0 && !includeZero {
			return
		}
		fmt.Fprintf(&b, "\toption %s '%d'\n", key, val)
	}
	optBool := func(key string, val, always bool) {
		if !val && !always {
			return
		}
		bit := "0"
		if val {
			bit = "1"
		}
		fmt.Fprintf(&b, "\toption %s '%s'\n", key, bit)
	}
	listStr := func(key string, items []string) {
		for _, item := range items {
			if item == "" {
				continue
			}
			fmt.Fprintf(&b, "\tlist %s %s\n", key, quoteUCIValue(item))
		}
	}
	listInt := func(key string, items []int) {
		for _, item := range items {
			fmt.Fprintf(&b, "\tlist %s '%d'\n", key, item)
		}
	}

	// 1. steer main
	if err := startSection("steer", value.Main.ID); err != nil {
		return nil, err
	}
	optInt("schema_version", value.Main.SchemaVersion, true)
	optBool("enabled", value.Main.Enabled, true)
	optStr("log_level", value.Main.LogLevel)
	optStr("probe_direct", value.Main.ProbeDirectURL)
	optStr("probe_proxy", value.Main.ProbeProxyURL)
	optStr("speedtest_proxy", value.Main.SpeedtestProxyURL)
	optInt("dns_cache_capacity", value.Main.DNSCacheCapacity, false)
	optBool("dns_cache_persist", value.Main.DNSCachePersist, false)
	optBool("dns_optimistic_cache", value.Main.DNSOptimisticCache, false)
	optStr("default_interface", value.Main.DefaultInterface)
	listStr("infra_domain", value.Main.InfraDomains)
	optBool("bypass_geoip_cn", value.Main.Bypass.GeoIPCN, false)
	listStr("bypass_iface", value.Main.Bypass.Interfaces)
	listStr("bypass_source_cidr", value.Main.Bypass.SourceCIDRs)
	listStr("bypass_dest_cidr", value.Main.Bypass.DestCIDRs)
	listStr("bypass_ipv6_suffix", value.Main.Bypass.IPv6Suffixes)
	listInt("bypass_port", value.Main.Bypass.Ports)
	listStr("bypass_port_range", value.Main.Bypass.PortRanges)
	listStr("proxy_override_ip", value.Main.Bypass.ProxyOverrideIPs)

	// 2. bootstrap
	if err := startSection("bootstrap", value.Bootstrap.ID); err != nil {
		return nil, err
	}
	optStr("protocol", value.Bootstrap.Protocol)
	optStr("server", value.Bootstrap.Server)
	optInt("server_port", value.Bootstrap.ServerPort, true)
	optStr("strategy", value.Bootstrap.Strategy)

	// 3. manual nodes
	for _, n := range value.Nodes {
		if n.SourceSubscription != "" {
			continue
		}
		if err := startSection("node", n.ID); err != nil {
			return nil, err
		}
		optBool("enabled", n.Enabled, true)
		optStr("name", n.Name)
		optStr("type", n.Type)
		optStr("server", n.Server)
		optInt("server_port", n.ServerPort, false)
		optStr("domain_strategy", n.DomainStrategy)
		optStr("uuid", n.UUID)
		optStr("username", n.Username)
		optStr("password", n.Password)
		optStr("private_key", n.PrivateKey)
		optStr("host_key", n.HostKey)
		listStr("host_key_algorithms", n.HostKeyAlgorithms)
		optStr("network", n.Network)
		optStr("transport", n.Transport)
		optStr("transport_path", n.TransportPath)
		optStr("transport_host", n.TransportHost)
		optStr("service_name", n.ServiceName)
		optStr("packet_encoding", n.PacketEncoding)
		optStr("flow", n.Flow)
		optStr("security", n.Security)
		optInt("alter_id", n.AlterID, false)
		optInt("version", n.Version, false)
		optStr("method", n.Method)
		optStr("plugin", n.Plugin)
		optStr("plugin_options", n.PluginOptions)
		optStr("congestion_control", n.CongestionControl)
		optStr("udp_relay_mode", n.UDPRelayMode)
		optBool("udp_over_stream", n.UDPOverStream, false)
		optBool("zero_rtt_handshake", n.ZeroRTTHandshake, false)
		optStr("heartbeat", n.Heartbeat)
		optBool("quic", n.QUIC, false)
		optStr("quic_congestion_control", n.QUICCongestionControl)
		optInt("insecure_concurrency", n.InsecureConcurrency, false)
		listStr("server_ports", n.ServerPorts)
		optStr("hop_interval", n.HopInterval)
		optStr("obfs_type", n.ObfsType)
		optStr("obfs_password", n.ObfsPassword)
		optInt("up_mbps", n.UpMbps, false)
		optInt("down_mbps", n.DownMbps, false)
		optStr("executable_path", n.ExecutablePath)
		listStr("extra_args", n.ExtraArgs)
		optStr("data_directory", n.DataDirectory)
		optStr("tls_server_name", n.TLSServerName)
		listStr("alpn", n.ALPN)
		optBool("insecure", n.Insecure, false)
		optStr("reality_public_key", n.RealityPublicKey)
		optStr("reality_short_id", n.RealityShortID)
		optStr("utls_fingerprint", n.UTLSFingerprint)
	}

	// 4. subscriptions
	for _, s := range value.Subscriptions {
		if err := startSection("subscription", s.ID); err != nil {
			return nil, err
		}
		optBool("enabled", s.Enabled, true)
		optStr("name", s.Name)
		optStr("url", s.URL)
		optStr("mode", s.Mode)
		optStr("update_interval", s.UpdateInterval)
	}

	// 5. routes
	for _, r := range value.Routes {
		if err := startSection("route", r.ID); err != nil {
			return nil, err
		}
		optBool("enabled", r.Enabled, true)
		optStr("name", r.Name)
		optStr("kind", r.Kind)
		optStr("node", r.Node)
		listStr("nodes", r.Nodes)
		optStr("udp_node", r.UDPNode)
		listStr("udp_nodes", r.UDPNodes)
		optStr("selection", r.Selection)
		optStr("detour", r.Detour)
		optStr("source_subscription", r.SourceSubscription)
	}

	// 6. dns_profiles
	for _, d := range value.DNSProfiles {
		if err := startSection("dns_profile", d.ID); err != nil {
			return nil, err
		}
		optBool("enabled", d.Enabled, true)
		optStr("name", d.Name)
		optStr("protocol", d.Protocol)
		optStr("server", d.Server)
		optInt("server_port", d.ServerPort, false)
		optStr("query_route", d.QueryRoute)
		optStr("domain_strategy", d.DomainStrategy)
		optStr("tls_server_name", d.TLSServerName)
		optStr("path", d.Path)
		optBool("insecure", d.Insecure, false)
		optStr("source_subscription", d.SourceSubscription)
	}

	// 7. local_proxies
	for _, p := range value.LocalProxies {
		if err := startSection("local_proxy", p.ID); err != nil {
			return nil, err
		}
		optBool("enabled", p.Enabled, true)
		optStr("name", p.Name)
		optStr("protocol", p.Protocol)
		optStr("listen", p.Listen)
		optInt("listen_port", p.ListenPort, false)
		optStr("username", p.Username)
		optStr("password", p.Password)
	}

	// 8. rule_sets
	for _, rs := range value.RuleSets {
		if err := startSection("rule_set", rs.ID); err != nil {
			return nil, err
		}
		optBool("enabled", rs.Enabled, true)
		optStr("name", rs.Name)
		optStr("format", rs.Format)
		optStr("url", rs.URL)
		optStr("detour", rs.Detour)
		optStr("update_interval", rs.UpdateInterval)
		optStr("source_subscription", rs.SourceSubscription)
	}

	// 9. rules
	for _, r := range value.Rules {
		if err := startSection("rule", r.ID); err != nil {
			return nil, err
		}
		optBool("enabled", r.Enabled, true)
		optBool("default", r.Default, false)
		optStr("name", r.Name)
		optStr("dns_profile", r.DNSProfile)
		optStr("route", r.Route)
		optStr("source_subscription", r.SourceSubscription)
		listStr("inbound", r.Inbound)
		listStr("rule_set", r.RuleSet)
		listStr("domain_match", r.DomainMatch)
		listStr("ip_match", r.IPMatch)
		listStr("source_ip_cidr", r.SourceIPCIDR)
		listStr("source_mac_address", r.SourceMACAddress)
		listStr("network", r.Network)
		listStr("protocol", r.Protocol)
		for _, port := range r.Port {
			fmt.Fprintf(&b, "\tlist port '%s'\n", strconv.Itoa(port))
		}
		listStr("port_range", r.PortRange)
	}

	return []byte(b.String()), nil
}

func quoteUCIValue(val string) string {
	if !strings.ContainsRune(val, '\'') {
		return "'" + val + "'"
	}
	replacer := strings.NewReplacer(`\`, `\\`, `"`, `\"`)
	return `"` + replacer.Replace(val) + `"`
}
