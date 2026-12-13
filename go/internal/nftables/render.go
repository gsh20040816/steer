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

type DirectRule struct {
	ID          string   `json:"id,omitempty"`
	SourceMACs  []string `json:"source_macs,omitempty"`
	SourceCIDRs []string `json:"source_cidrs,omitempty"`
	DestCIDRs   []string `json:"dest_cidrs,omitempty"`
	Networks    []string `json:"networks,omitempty"`
	Ports       []int    `json:"ports,omitempty"`
	PortRanges  []string `json:"port_ranges,omitempty"`
}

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
	DirectRules      []DirectRule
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
	if len(cfg.Bypass.Ports) > 0 || len(cfg.Bypass.PortRanges) > 0 {
		add(fmt.Sprintf("\t\tmeta l4proto { tcp, udp } th dport { %s } counter meta mark set %s return", portSetExpr(cfg.Bypass.Ports, cfg.Bypass.PortRanges), markHex))
	}
	for _, rule := range cfg.DirectRules {
		if ifaceDir == "oifname" && (len(rule.SourceMACs) > 0 || len(rule.SourceCIDRs) > 0) {
			continue
		}
		emitDirectRule(lines, rule, markHex)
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

// CollectDirectRules extracts leading direct-routed rules that rely solely
// on static L2-L4 selectors and precede any enabled non-direct rule.
func CollectDirectRules(value model.Intent) []DirectRule {
	routes := make(map[string]model.Route, len(value.Routes))
	for _, route := range value.Routes {
		routes[route.ID] = route
	}
	var out []DirectRule
	for _, rule := range value.Rules {
		if !rule.Enabled {
			continue
		}
		if rule.Default {
			break
		}
		route, exists := routes[rule.Route]
		if !exists || route.Kind != "direct" {
			break
		}
		if rule.AllowedIPs || len(rule.Inbound) > 0 || len(rule.RuleSet) > 0 || len(rule.DomainMatch) > 0 || len(rule.Protocol) > 0 {
			continue
		}
		hasGeoIP := false
		for _, expr := range rule.IPMatch {
			if strings.HasPrefix(expr, "geoip:") {
				hasGeoIP = true
				break
			}
		}
		if hasGeoIP {
			continue
		}
		if len(rule.SourceIPCIDR)+len(rule.IPMatch)+len(rule.Network)+len(rule.Port)+len(rule.PortRange) == 0 {
			continue
		}
		macs := make([]string, 0, len(rule.SourceMACAddress))
		for _, mac := range rule.SourceMACAddress {
			macs = append(macs, strings.ToLower(strings.TrimSpace(mac)))
		}
		slices.Sort(macs)
		macs = slices.Compact(macs)
		out = append(out, DirectRule{
			ID:          rule.ID,
			SourceMACs:  macs,
			SourceCIDRs: append([]string(nil), rule.SourceIPCIDR...),
			DestCIDRs:   append([]string(nil), rule.IPMatch...),
			Networks:    append([]string(nil), rule.Network...),
			Ports:       append([]int(nil), rule.Port...),
			PortRanges:  append([]string(nil), rule.PortRange...),
		})
	}
	return out
}

func emitDirectRule(lines *[]string, rule DirectRule, markHex string) {
	macClause := ""
	if len(rule.SourceMACs) > 0 {
		macClause = fmt.Sprintf("ether saddr { %s }", strings.Join(rule.SourceMACs, ", "))
	}
	l4 := l4MatchExpr(rule.Networks, rule.Ports, rule.PortRanges)
	srcV4, srcV6 := splitIPs(rule.SourceCIDRs)
	dstV4, dstV6 := splitIPs(rule.DestCIDRs)
	hasSrc := len(rule.SourceCIDRs) > 0
	hasDst := len(rule.DestCIDRs) > 0

	emit := func(familyClauses ...string) {
		var parts []string
		if macClause != "" {
			parts = append(parts, macClause)
		}
		parts = append(parts, familyClauses...)
		if l4 != "" {
			parts = append(parts, l4)
		}
		if len(parts) == 0 {
			return
		}
		*lines = append(*lines, fmt.Sprintf("\t\t%s counter meta mark set %s return", strings.Join(parts, " "), markHex))
	}

	if !hasSrc && !hasDst {
		emit()
		return
	}
	if (!hasSrc || len(srcV4) > 0) && (!hasDst || len(dstV4) > 0) {
		var clauses []string
		if len(srcV4) > 0 {
			clauses = append(clauses, fmt.Sprintf("ip saddr { %s }", strings.Join(srcV4, ", ")))
		}
		if len(dstV4) > 0 {
			clauses = append(clauses, fmt.Sprintf("ip daddr { %s }", strings.Join(dstV4, ", ")))
		}
		emit(clauses...)
	}
	if (!hasSrc || len(srcV6) > 0) && (!hasDst || len(dstV6) > 0) {
		var clauses []string
		if len(srcV6) > 0 {
			clauses = append(clauses, fmt.Sprintf("ip6 saddr { %s }", strings.Join(srcV6, ", ")))
		}
		if len(dstV6) > 0 {
			clauses = append(clauses, fmt.Sprintf("ip6 daddr { %s }", strings.Join(dstV6, ", ")))
		}
		emit(clauses...)
	}
}

func l4MatchExpr(networks []string, ports []int, portRanges []string) string {
	hasTCP, hasUDP := false, false
	for _, n := range networks {
		switch n {
		case "tcp":
			hasTCP = true
		case "udp":
			hasUDP = true
		}
	}
	hasPorts := len(ports) > 0 || len(portRanges) > 0
	protoExpr := ""
	switch {
	case hasTCP && hasUDP, !hasTCP && !hasUDP && hasPorts:
		protoExpr = "meta l4proto { tcp, udp }"
	case hasTCP:
		protoExpr = "meta l4proto tcp"
	case hasUDP:
		protoExpr = "meta l4proto udp"
	}
	if protoExpr == "" {
		return ""
	}
	if !hasPorts {
		return protoExpr
	}
	return fmt.Sprintf("%s th dport { %s }", protoExpr, portSetExpr(ports, portRanges))
}

func portSetExpr(ports []int, portRanges []string) string {
	type entry struct {
		start int
		end   int
		text  string
	}
	entries := make([]entry, 0, len(ports)+len(portRanges))
	for _, p := range ports {
		entries = append(entries, entry{start: p, end: p, text: strconv.Itoa(p)})
	}
	for _, r := range portRanges {
		norm := strings.ReplaceAll(strings.TrimSpace(r), ":", "-")
		parts := strings.SplitN(norm, "-", 2)
		start, _ := strconv.Atoi(parts[0])
		end := start
		if len(parts) == 2 {
			end, _ = strconv.Atoi(parts[1])
		}
		entries = append(entries, entry{start: start, end: end, text: norm})
	}
	slices.SortFunc(entries, func(a, b entry) int {
		if a.start != b.start {
			return a.start - b.start
		}
		if a.end != b.end {
			return a.end - b.end
		}
		return strings.Compare(a.text, b.text)
	})
	tokens := make([]string, 0, len(entries))
	for _, e := range entries {
		tokens = append(tokens, e.text)
	}
	tokens = slices.Compact(tokens)
	return strings.Join(tokens, ", ")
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
