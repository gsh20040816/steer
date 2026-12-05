// SPDX-License-Identifier: GPL-3.0-or-later

// Package nftables renders the platform-shared `table inet steer` ruleset
// providing dual-stack 0x2024 kernel bypass, ICMP direct passthrough, and
// local DNS interception for OpenWrt and Linux.
package nftables

import (
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

type Config struct {
	TunInterface     string
	InputMark        int
	OutputMark       int
	DNSPort          int
	DNSPort6         int
	IncludeDNSInput  bool
	IncludeNTPBypass bool
	UnderlayIPv4     []string
	UnderlayIPv6     []string
	Bypass           model.Bypass
	GeoIPCNFile      string
	WGAllowedV4      []string
	WGAllowedV6      []string
}

// Render generates the complete `table inet steer` nftables script.
func Render(cfg Config) string {
	dnsPort6 := cfg.DNSPort6
	if dnsPort6 == 0 {
		dnsPort6 = cfg.DNSPort
	}
	markHex := fmt.Sprintf("0x%x", cfg.OutputMark)

	proxyOverrideV4, proxyOverrideV6 := splitIPs(cfg.Bypass.ProxyOverrideIPs)
	bypassSrcV4, bypassSrcV6 := splitIPs(cfg.Bypass.SourceCIDRs)
	bypassDstV4, bypassDstV6 := splitIPs(cfg.Bypass.DestCIDRs)
	underlayV4, underlayV6 := cfg.UnderlayIPv4, cfg.UnderlayIPv6
	wgV4, wgV6 := cfg.WGAllowedV4, cfg.WGAllowedV6

	var lines []string
	add := func(values ...string) { lines = append(lines, values...) }

	add("table inet steer {")

	// Named interval sets for O(log N) kernel lookups and atomic updates.
	emitSet(&lines, "underlay_v4", "ipv4_addr", underlayV4)
	emitSet(&lines, "underlay_v6", "ipv6_addr", underlayV6)
	emitSet(&lines, "proxy_override_v4", "ipv4_addr", proxyOverrideV4)
	emitSet(&lines, "proxy_override_v6", "ipv6_addr", proxyOverrideV6)
	emitSet(&lines, "bypass_src_v4", "ipv4_addr", bypassSrcV4)
	emitSet(&lines, "bypass_src_v6", "ipv6_addr", bypassSrcV6)
	emitSet(&lines, "bypass_dst_v4", "ipv4_addr", bypassDstV4)
	emitSet(&lines, "bypass_dst_v6", "ipv6_addr", bypassDstV6)
	if len(wgV4) > 0 {
		emitSet(&lines, "wg_allowed_v4", "ipv4_addr", wgV4)
	}
	if len(wgV6) > 0 {
		emitSet(&lines, "wg_allowed_v6", "ipv6_addr", wgV6)
	}
	if cfg.Bypass.GeoIPCN {
		// Populated atomically via `include` or `nft -f steer-geoip-cn.nft`.
		emitSet(&lines, "geoip_cn_v4", "ipv4_addr", nil)
		emitSet(&lines, "geoip_cn_v6", "ipv6_addr", nil)
	}

	emitBypassChain(&lines, "bypass_prerouting", "type filter hook prerouting priority mangle - 2; policy accept;",
		"iifname", cfg, markHex, wgV4, wgV6, false)
	emitBypassChain(&lines, "bypass_output", "type route hook output priority mangle - 3; policy accept;",
		"oifname", cfg, markHex, wgV4, wgV6, cfg.IncludeNTPBypass)

	// 3. Local DNS interception shims (unchanged semantics, without MAC hacks).
	add("\tchain dns_prerouting {",
		"\t\ttype nat hook prerouting priority dstnat - 2; policy accept;",
		fmt.Sprintf("\t\tiifname %q return", cfg.TunInterface),
		fmt.Sprintf("\t\tmeta mark %s return", markHex),
		"\t\tfib daddr type != local return",
		fmt.Sprintf("\t\tmeta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 counter redirect to :%d", cfg.DNSPort),
		fmt.Sprintf("\t\tip6 saddr fe80::/10 meta l4proto { tcp, udp } th dport 53 counter redirect to :%d", dnsPort6),
		"\t\tmeta nfproto ipv6 meta l4proto { tcp, udp } th dport 53 counter dnat ip6 to fdfe:dcba:9876::2",
		"\t}",
		"\tchain dns_output {",
		"\t\ttype nat hook output priority mangle - 2; policy accept;",
		fmt.Sprintf("\t\toifname %q return", cfg.TunInterface),
		fmt.Sprintf("\t\tmeta mark %s counter return", markHex),
		"\t\tfib daddr type != local return",
		fmt.Sprintf("\t\tmeta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 counter dnat ip to 127.0.0.1:%d", cfg.DNSPort),
		fmt.Sprintf("\t\tmeta nfproto ipv6 meta l4proto { tcp, udp } th dport 53 counter dnat ip6 to [::1]:%d", dnsPort6),
		"\t}",
		"\tchain dns_postrouting {",
		"\t\ttype nat hook postrouting priority srcnat - 2; policy accept;",
		fmt.Sprintf("\t\tmeta nfproto ipv4 meta l4proto { tcp, udp } ip daddr 127.0.0.1 th dport %d counter snat ip to 127.0.0.1", cfg.DNSPort),
		fmt.Sprintf("\t\tmeta nfproto ipv6 meta l4proto { tcp, udp } ip6 daddr ::1 th dport %d counter snat ip6 to ::1", dnsPort6),
		"\t}",
	)
	if cfg.IncludeDNSInput {
		dnsPorts := intList([]int{cfg.DNSPort, dnsPort6})
		add("\tchain dns_input {",
			"\t\ttype filter hook input priority filter; policy accept;",
			fmt.Sprintf("\t\tmeta l4proto { tcp, udp } th dport { %s } ct status dnat counter accept", dnsPorts),
			fmt.Sprintf("\t\tmeta l4proto { tcp, udp } th dport { %s } counter reject", dnsPorts),
			"\t}",
		)
	}
	add("}")
	if cfg.Bypass.GeoIPCN && cfg.GeoIPCNFile != "" {
		add(fmt.Sprintf("include %q", cfg.GeoIPCNFile))
	}
	add("")
	return strings.Join(lines, "\n")
}

func emitBypassChain(lines *[]string, name, hook, ifaceDir string, cfg Config, markHex string, wgV4, wgV6 []string, includeNTP bool) {
	add := func(values ...string) { *lines = append(*lines, values...) }
	add("\tchain "+name+" {",
		"\t\t"+hook,
	)
	if ifaceDir == "iifname" && cfg.InputMark != 0 {
		// Preserve Full-Cone / multi-IP UDP (e.g. Teredo, P2P gaming): inbound UDP
		// flows originating from steer0 arrive with ct mark 0, so without marking
		// ct mark here, sing-box auto_redirect's prerouting_udp_icmp treats LAN/host
		// replies (ct direction reply) as ct mark != InputMark and diverts them
		// to OutputMark (direct bypass) instead of back through steer0.
		add(fmt.Sprintf("\t\tiifname %q meta l4proto udp ct mark 0 ct mark set 0x%x return", cfg.TunInterface, cfg.InputMark))
	}
	add(
		// Keep oifname "steer0" return in bypass_output: on OpenWrt, WAN IPv6
		// default routes in table main are source-specific (default from PD/64),
		// so locally-originated IPv6 sockets initially routed to steer0 bind its
		// ULA address and fail with ENETUNREACH if rerouted in OUTPUT.
		fmt.Sprintf("\t\t%s %q return", ifaceDir, cfg.TunInterface),
		fmt.Sprintf("\t\tmeta mark %s return", markHex),
	)
	if includeNTP {
		add(fmt.Sprintf("\t\tmeta l4proto udp udp dport 123 counter meta mark set %s return", markHex))
	}
	if len(wgV4) > 0 {
		add("\t\tmeta l4proto icmp ip daddr @wg_allowed_v4 return")
	}
	if len(wgV6) > 0 {
		add("\t\tmeta l4proto icmpv6 ip6 daddr @wg_allowed_v6 return")
	}
	add(fmt.Sprintf("\t\tmeta l4proto { icmp, icmpv6 } meta mark set %s return", markHex),
		"\t\tmeta l4proto { tcp, udp } th dport 53 return",
	)
	if len(cfg.Bypass.Interfaces) > 0 {
		add(fmt.Sprintf("\t\t%s { %s } counter meta mark set %s return", ifaceDir, quoteList(cfg.Bypass.Interfaces), markHex))
	}
	// Underlay safety invariant MUST precede proxy_override to prevent routing loops.
	add(fmt.Sprintf("\t\tip daddr @underlay_v4 counter meta mark set %s return", markHex),
		fmt.Sprintf("\t\tip6 daddr @underlay_v6 counter meta mark set %s return", markHex),
		"\t\tip daddr @proxy_override_v4 return",
		"\t\tip6 daddr @proxy_override_v6 return",
		fmt.Sprintf("\t\tip saddr @bypass_src_v4 counter meta mark set %s return", markHex),
		fmt.Sprintf("\t\tip6 saddr @bypass_src_v6 counter meta mark set %s return", markHex),
		fmt.Sprintf("\t\tip daddr @bypass_dst_v4 counter meta mark set %s return", markHex),
		fmt.Sprintf("\t\tip6 daddr @bypass_dst_v6 counter meta mark set %s return", markHex),
	)
	for _, suffix := range normalizeIPv6Suffixes(cfg.Bypass.IPv6Suffixes) {
		add(fmt.Sprintf("\t\tip6 saddr & ::ffff:ffff:ffff:ffff == %s counter meta mark set %s return", suffix, markHex))
	}
	if len(cfg.Bypass.Ports) > 0 {
		add(fmt.Sprintf("\t\tmeta l4proto { tcp, udp } th dport { %s } counter meta mark set %s return", intList(cfg.Bypass.Ports), markHex))
	}
	if cfg.Bypass.GeoIPCN {
		add(fmt.Sprintf("\t\tip daddr @geoip_cn_v4 counter meta mark set %s return", markHex),
			fmt.Sprintf("\t\tip6 daddr @geoip_cn_v6 counter meta mark set %s return", markHex),
		)
	}
	add("\t}")
}

func emitSet(lines *[]string, name, addrType string, elements []string) {
	*lines = append(*lines, fmt.Sprintf("\tset %s {", name), fmt.Sprintf("\t\ttype %s", addrType), "\t\tflags interval; auto-merge;")
	if len(elements) > 0 {
		*lines = append(*lines, fmt.Sprintf("\t\telements = { %s }", strings.Join(elements, ", ")))
	}
	*lines = append(*lines, "\t}")
}

// SplitWireGuardPrefixes extracts non-default WireGuard allowed prefixes split
// into IPv4 and IPv6 lists for ICMP exemption.
func SplitWireGuardPrefixes(tunnels []model.WireGuardTunnel) (v4, v6 []string) {
	var all []string
	for _, t := range tunnels {
		if !t.Enabled {
			continue
		}
		for _, p := range t.AllowedPrefixes() {
			if p != "0.0.0.0/0" && p != "::/0" {
				all = append(all, p)
			}
		}
	}
	return splitIPs(all)
}

func splitIPs(raws []string) (v4, v6 []string) {
	for _, raw := range raws {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		if prefix, err := netip.ParsePrefix(raw); err == nil {
			prefix = prefix.Masked()
			if prefix.Addr().Is4() {
				v4 = append(v4, prefix.String())
			} else {
				v6 = append(v6, prefix.String())
			}
			continue
		}
		if addr, err := netip.ParseAddr(raw); err == nil {
			addr = addr.Unmap()
			if addr.Is4() {
				v4 = append(v4, addr.String())
			} else {
				v6 = append(v6, addr.String())
			}
		}
	}
	slices.Sort(v4)
	v4 = slices.Compact(v4)
	slices.Sort(v6)
	v6 = slices.Compact(v6)
	return v4, v6
}

func quoteList(values []string) string {
	sorted := append([]string(nil), values...)
	slices.Sort(sorted)
	sorted = slices.Compact(sorted)
	quoted := make([]string, len(sorted))
	for i, v := range sorted {
		quoted[i] = fmt.Sprintf("%q", v)
	}
	return strings.Join(quoted, ", ")
}

func intList(values []int) string {
	sorted := append([]int(nil), values...)
	slices.Sort(sorted)
	sorted = slices.Compact(sorted)
	out := make([]string, len(sorted))
	for i, v := range sorted {
		out[i] = strconv.Itoa(v)
	}
	return strings.Join(out, ", ")
}

func normalizeIPv6Suffixes(raws []string) []string {
	var out []string
	for _, raw := range raws {
		addr, err := netip.ParseAddr(strings.TrimSpace(raw))
		if err != nil || !addr.Is6() || addr.Is4In6() {
			continue
		}
		out = append(out, addr.String())
	}
	slices.Sort(out)
	return slices.Compact(out)
}
