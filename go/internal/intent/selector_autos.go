// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import (
	"fmt"
	"net/netip"
	"net/url"
	"slices"
	"strings"
)

const (
	MaxSelectorAutoScriptBytes = 16384
	MaxSelectorAutosPerGroup   = 8
	// SelectorAutoURLTestTarget is a reserved target ID for multi-node proxy
	// pools (kind="single") that delegates selection to sing-box's urltest
	// outbound (-auto / -udp-auto). "@" cannot appear in any valid node ID.
	SelectorAutoURLTestTarget = "@auto"
)

// SelectorAutoScriptValidator is optionally registered by internal/smartswitch
// (macOS builds) to perform full Starlark AST syntax validation without
// linking go.starlark.net into OpenWrt/Linux binaries.
var SelectorAutoScriptValidator func(src string) error

// SelectorAuto is a local overlay attaching automatic probe-driven switching
// to any switchable exit group: an enabled selector route (local or
// subscription-managed) or a multi-node single route (primary or UDP pool).
// Multiple named policies may coexist on the same exit group, distinguished by
// ID. Subscriptions never write or modify SelectorAutos.
type SelectorAuto struct {
	ID              string             `json:"id,omitempty"`
	Name            string             `json:"name,omitempty"`
	Route           string             `json:"route"`
	UDP             bool               `json:"udp,omitempty"`
	Mode            string             `json:"mode"` // "rules" or "script"
	DefaultAuto     bool               `json:"default_auto,omitempty"`
	Fallback        string             `json:"fallback"`
	IntervalSeconds int                `json:"interval_seconds,omitempty"`
	FailThreshold   int                `json:"fail_threshold,omitempty"`
	Rules           []SelectorAutoRule `json:"rules,omitempty"`
	Script          string             `json:"script,omitempty"`
}

// SelectorAutoKey uniquely identifies an exit group by route ID and UDP flag.
// ":" cannot appear in any valid route ID.
func SelectorAutoKey(routeID string, udp bool) string {
	if udp {
		return routeID + ":udp"
	}
	return routeID
}

// SelectorAutoPolicyKey uniquely identifies one smart-switch policy on an exit
// group. Neither ":" nor "#" can appear in any valid route or policy ID.
func SelectorAutoPolicyKey(routeID string, udp bool, policyID string) string {
	base := SelectorAutoKey(routeID, udp)
	if policyID == "" {
		return base
	}
	return base + "#" + policyID
}

func (s SelectorAuto) PolicyKey() string {
	return SelectorAutoPolicyKey(s.Route, s.UDP, s.ID)
}

func (s SelectorAuto) DisplayName() string {
	if trimmed := strings.TrimSpace(s.Name); trimmed != "" {
		return trimmed
	}
	if s.ID != "" {
		return s.ID
	}
	return "智能切换"
}

type SelectorAutoRule struct {
	Name   string              `json:"name,omitempty"`
	Target string              `json:"target"`
	Probes []SelectorAutoProbe `json:"probes"`
}

type SelectorAutoProbe struct {
	Kind         string   `json:"kind"` // "dns", "tcp", "http", "subnet"
	Server       string   `json:"server,omitempty"`
	Port         int      `json:"port,omitempty"`
	Domain       string   `json:"domain,omitempty"`
	QType        string   `json:"qtype,omitempty"` // "", "A", "AAAA", "TXT"
	ExpectIPs    []string `json:"expect_ips,omitempty"`
	ExpectText   []string `json:"expect_text,omitempty"`
	URL          string   `json:"url,omitempty"`
	ExpectStatus []int    `json:"expect_status,omitempty"`
	TLSSHA256    string   `json:"tls_sha256,omitempty"`
	Insecure     bool     `json:"insecure,omitempty"`
	CIDRs        []string `json:"cidrs,omitempty"`
	TimeoutMS    int      `json:"timeout_ms,omitempty"`
	Negate       bool     `json:"negate,omitempty"`
}

func (v Intent) SelectorAutoFor(routeID string) (SelectorAuto, bool) {
	return v.SelectorAutoForTarget(routeID, false)
}

func (v Intent) SelectorAutoForTarget(routeID string, udp bool) (SelectorAuto, bool) {
	for _, item := range v.Main.SelectorAutos {
		if item.Route == routeID && item.UDP == udp {
			return item, true
		}
	}
	return SelectorAuto{}, false
}

// SelectorAutosForTarget returns all smart-switch policies configured on
// (routeID, udp) in declaration order.
func (v Intent) SelectorAutosForTarget(routeID string, udp bool) []SelectorAuto {
	var list []SelectorAuto
	for _, item := range v.Main.SelectorAutos {
		if item.Route == routeID && item.UDP == udp {
			list = append(list, item)
		}
	}
	return list
}

// ValidateSelectorAutoScript checks script size and, when Starlark support is
// linked in, performs static Starlark syntax and `def select(ctx):` checks.
func ValidateSelectorAutoScript(src string) error {
	if strings.TrimSpace(src) == "" {
		return fmt.Errorf("脚本不能为空")
	}
	if len(src) > MaxSelectorAutoScriptBytes {
		return fmt.Errorf("脚本超过 %d 字节上限", MaxSelectorAutoScriptBytes)
	}
	if SelectorAutoScriptValidator != nil {
		return SelectorAutoScriptValidator(src)
	}
	return nil
}

// NormalizeFingerprint strips optional colons/spaces and lowercases a SHA-256 hex digest.
func NormalizeFingerprint(value string) string {
	trimmed := strings.TrimSpace(value)
	trimmed = strings.ReplaceAll(trimmed, ":", "")
	trimmed = strings.ReplaceAll(trimmed, " ", "")
	return strings.ToLower(trimmed)
}

func isHexSHA256(value string) bool {
	clean := NormalizeFingerprint(value)
	if len(clean) != 64 {
		return false
	}
	for _, r := range clean {
		if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}

// IsDisallowedProbeAddr rejects loopback, unspecified, and multicast targets
// that cannot belong to a physical LAN/WAN probe endpoint.
func IsDisallowedProbeAddr(addr netip.Addr) bool {
	a := addr.Unmap()
	return !a.IsValid() || a.IsLoopback() || a.IsUnspecified() || a.IsMulticast()
}

// PruneSelectorAutos reconciles Main.SelectorAutos after policy subscription
// refreshes, subscription deletions, or route/node edits so stale references
// never break overall configuration validation.
func PruneSelectorAutos(v *Intent) bool {
	if v == nil || len(v.Main.SelectorAutos) == 0 {
		return false
	}
	routes := make(map[string]Route, len(v.Routes))
	for _, r := range v.Routes {
		routes[r.ID] = r
	}
	nodes := make(map[string]Node, len(v.Nodes))
	for _, n := range v.Nodes {
		nodes[n.ID] = n
	}

	changed := false
	seen := make(map[string]bool, len(v.Main.SelectorAutos))
	hasDefault := make(map[string]bool)
	kept := make([]SelectorAuto, 0, len(v.Main.SelectorAutos))
	for _, item := range v.Main.SelectorAutos {
		key := item.PolicyKey()
		if seen[key] {
			changed = true
			continue
		}
		seen[key] = true

		route, ok := routes[item.Route]
		if !ok || !route.Enabled {
			changed = true
			continue
		}

		var validTargets []string
		targetSet := map[string]bool{}
		switch route.Kind {
		case "selector":
			if item.UDP {
				changed = true
				continue
			}
			for _, m := range route.Members {
				if child, exists := routes[m]; exists && child.Enabled {
					validTargets = append(validTargets, m)
					targetSet[m] = true
				}
			}
			if len(validTargets) < 2 {
				changed = true
				continue
			}
		case "single":
			pool := route.PrimaryNodes()
			if item.UDP {
				pool = route.UDPNodePool()
			}
			for _, id := range pool {
				// On unattached Saved Config (config.json), subscription nodes
				// are stored outside v.Nodes while the route's Nodes/UDPNodes
				// slice already reflects the active pool; only exclude nodes
				// explicitly present and disabled in v.Nodes.
				if node, exists := nodes[id]; exists && !node.Enabled {
					continue
				}
				validTargets = append(validTargets, id)
				targetSet[id] = true
			}
			if len(validTargets) < 2 {
				changed = true
				continue
			}
			validTargets = append(validTargets, SelectorAutoURLTestTarget)
			targetSet[SelectorAutoURLTestTarget] = true
		default:
			changed = true
			continue
		}

		updated := item
		if updated.Mode == "rules" {
			rules := make([]SelectorAutoRule, 0, len(updated.Rules))
			for _, rule := range updated.Rules {
				if targetSet[rule.Target] {
					rules = append(rules, rule)
				} else {
					changed = true
				}
			}
			if len(rules) == 0 {
				changed = true
				continue
			}
			updated.Rules = rules
		}
		if !targetSet[updated.Fallback] {
			chosen := validTargets[0]
			if route.Kind == "single" {
				chosen = SelectorAutoURLTestTarget
			} else if updated.Mode == "rules" && len(updated.Rules) > 0 {
				for _, m := range validTargets {
					if m != updated.Rules[0].Target {
						chosen = m
						break
					}
				}
			}
			updated.Fallback = chosen
			changed = true
		}
		groupKey := SelectorAutoKey(updated.Route, updated.UDP)
		if updated.DefaultAuto {
			if hasDefault[groupKey] {
				updated.DefaultAuto = false
				changed = true
			} else {
				hasDefault[groupKey] = true
			}
		}
		kept = append(kept, updated)
	}
	if !changed {
		return false
	}
	if len(kept) == 0 {
		v.Main.SelectorAutos = nil
	} else {
		v.Main.SelectorAutos = kept
	}
	return true
}

// ValidateSelectorAutoEntry validates a single SelectorAuto against its
// selector's enabled member IDs. Used by both canonical validation and the
// live/offline probe dry-run endpoint.
func ValidateSelectorAutoEntry(item SelectorAuto, members []string, fail func(string), warn func(string)) {
	memberSet := make(map[string]bool, len(members))
	for _, m := range members {
		if m != "" {
			memberSet[m] = true
		}
	}
	if item.Fallback == "" || !memberSet[item.Fallback] {
		fail("兜底出口必须是该出口组中已启用的成员")
	}
	if item.IntervalSeconds != 0 && (item.IntervalSeconds < 5 || item.IntervalSeconds > 3600) {
		fail("复查间隔必须在 5 至 3600 秒之间")
	}
	if item.FailThreshold != 0 && (item.FailThreshold < 1 || item.FailThreshold > 10) {
		fail("防抖阈值必须在 1 至 10 次之间")
	}
	switch item.Mode {
	case "rules":
		if strings.TrimSpace(item.Script) != "" {
			fail("规则模式下不能同时填写脚本")
		}
		if len(item.Rules) < 1 || len(item.Rules) > 16 {
			fail("规则模式需要 1 至 16 条条件分支")
			return
		}
		for i, rule := range item.Rules {
			if !memberSet[rule.Target] {
				fail(fmt.Sprintf("第 %d 条分支的目标出口不在出口组成员内", i+1))
			}
			if len(rule.Probes) < 1 || len(rule.Probes) > 8 {
				fail(fmt.Sprintf("第 %d 条分支需要 1 至 8 个探针", i+1))
				continue
			}
			for j, probe := range rule.Probes {
				validateSelectorAutoProbe(probe, func(reason string) {
					fail(fmt.Sprintf("第 %d 条分支第 %d 个探针：%s", i+1, j+1, reason))
				}, func(reason string) {
					if warn != nil {
						warn(fmt.Sprintf("第 %d 条分支第 %d 个探针：%s", i+1, j+1, reason))
					}
				})
			}
		}
	case "script":
		if len(item.Rules) > 0 {
			fail("脚本模式下不能同时填写规则分支")
		}
		if err := ValidateSelectorAutoScript(item.Script); err != nil {
			fail(err.Error())
		}
	default:
		fail("模式必须为 rules 或 script")
	}
}

func validateSelectorAutos(v Intent, routes map[string]Route, nodes map[string]Node, fail, warn issueFn) {
	seen := map[string]bool{}
	groupCounts := map[string]int{}
	groupDefaults := map[string]bool{}
	smartTags := map[string]string{}
	for _, item := range v.Main.SelectorAutos {
		label := item.PolicyKey()
		if item.Route == "" {
			label = "(未指定)"
		}
		invalid := func(reason string) {
			fail("INVALID_SELECTOR_AUTO", "steer", v.Main.ID, "selector_autos", "出口组智能切换 "+label+"："+reason)
		}
		warnMsg := func(reason string) {
			if warn == nil {
				return
			}
			warn("INSECURE_SELECTOR_AUTO_PROBE", "steer", v.Main.ID, "selector_autos", "出口组智能切换 "+label+"："+reason)
		}
		if item.Route == "" {
			invalid("缺少出口组 ID")
			continue
		}
		if item.ID != "" && !validID.MatchString(item.ID) {
			invalid("策略 ID 只能包含小写字母、数字、下划线或短横线，且须以字母开头（最多 32 字符）")
			continue
		}
		if len(strings.TrimSpace(item.Name)) > 64 {
			invalid("策略名称不能超过 64 个字符")
			continue
		}
		if seen[label] {
			invalid("同一个出口组下存在重复的智能切换策略 ID")
			continue
		}
		seen[label] = true

		groupKey := SelectorAutoKey(item.Route, item.UDP)
		groupCounts[groupKey]++
		if groupCounts[groupKey] > MaxSelectorAutosPerGroup {
			invalid(fmt.Sprintf("同一个出口组最多配置 %d 条智能切换策略", MaxSelectorAutosPerGroup))
			continue
		}
		if item.DefaultAuto {
			if groupDefaults[groupKey] {
				invalid("同一个出口组只能将一条智能切换策略设为默认")
				continue
			}
			groupDefaults[groupKey] = true
		}

		route, ok := routes[item.Route]
		if !ok || !route.Enabled {
			invalid("关联出口组不存在或已停用，请在「分流与出口」移除本地智能切换配置")
			continue
		}

		var members []string
		var smartTag string
		switch route.Kind {
		case "selector":
			if item.UDP {
				invalid("混合出口组不支持独立 UDP 智能切换")
				continue
			}
			smartTag = item.Route + "-smart"
			if item.ID != "" {
				smartTag += "-" + item.ID
			}
			if _, collides := routes[smartTag]; collides {
				invalid("内部智能出口标签与已有路由 " + smartTag + " 冲突")
				continue
			}
			for _, m := range route.Members {
				if child, exists := routes[m]; exists && child.Enabled {
					members = append(members, m)
				}
			}
			if len(members) < 2 {
				invalid("关联出口组需要至少两个已启用成员")
				continue
			}
		case "single":
			suffix := "-smart"
			pool := route.PrimaryNodes()
			if item.UDP {
				suffix = "-udp-smart"
				pool = route.UDPNodePool()
			}
			smartTag = item.Route + suffix
			if item.ID != "" {
				smartTag += "-" + item.ID
			}
			if _, collides := routes[smartTag]; collides {
				invalid("内部智能出口标签与已有路由 " + smartTag + " 冲突")
				continue
			}
			for _, id := range pool {
				if node, exists := nodes[id]; exists && node.Enabled {
					members = append(members, id)
				}
			}
			if len(members) < 2 {
				invalid("代理出口组需要至少两个已启用候选节点才能启用智能切换")
				continue
			}
			members = append(members, SelectorAutoURLTestTarget)
		default:
			invalid("该路由类型不支持智能切换，请在「分流与出口」移除本地智能切换配置")
			continue
		}
		if other, dupTag := smartTags[smartTag]; dupTag {
			invalid("内部智能出口标签 steer-route-" + smartTag + " 与 " + other + " 冲突")
			continue
		}
		smartTags[smartTag] = label
		ValidateSelectorAutoEntry(item, members, invalid, warnMsg)
	}
}

func validateSelectorAutoProbe(probe SelectorAutoProbe, invalid func(string), warn func(string)) {
	if probe.TimeoutMS != 0 && (probe.TimeoutMS < 100 || probe.TimeoutMS > 10000) {
		invalid("超时时间必须在 100 至 10000 毫秒之间")
	}
	switch probe.Kind {
	case "dns":
		addr, err := netip.ParseAddr(strings.TrimSpace(probe.Server))
		if err != nil {
			invalid("DNS 探针服务器必须是 IP 地址")
		} else if IsDisallowedProbeAddr(addr) {
			invalid("DNS 探针服务器不能使用回环、未指定或组播地址")
		}
		if probe.Port != 0 && (probe.Port < 1 || probe.Port > 65535) {
			invalid("DNS 端口必须在 1 至 65535 之间")
		}
		if !validDomain(strings.TrimSuffix(strings.TrimSpace(probe.Domain), ".")) {
			invalid("DNS 探针必须填写有效查询域名")
		}
		qtype := strings.ToUpper(strings.TrimSpace(probe.QType))
		if qtype != "" && !slices.Contains([]string{"A", "AAAA", "TXT"}, qtype) {
			invalid("DNS 查询类型仅支持 A、AAAA 或 TXT")
		}
		if qtype == "TXT" && len(probe.ExpectIPs) > 0 {
			invalid("TXT 查询不能填写期望 IP，请改用期望文本（expect_text）")
		}
		if qtype != "TXT" && len(probe.ExpectText) > 0 {
			invalid("期望文本（expect_text）仅适用于 TXT 查询")
		}
		for _, expect := range probe.ExpectIPs {
			trimmed := strings.TrimSpace(expect)
			if _, err := netip.ParseAddr(trimmed); err != nil {
				if _, err := netip.ParsePrefix(trimmed); err != nil {
					invalid("期望 IP/网段格式无效：" + expect)
				}
			}
		}
		for _, expect := range probe.ExpectText {
			if strings.TrimSpace(expect) == "" {
				invalid("期望文本不能为空字符串")
			}
		}
		if probe.URL != "" || len(probe.ExpectStatus) > 0 || probe.TLSSHA256 != "" || probe.Insecure || len(probe.CIDRs) > 0 {
			invalid("DNS 探针不能包含 HTTP 或网段字段")
		}
	case "tcp":
		addr, err := netip.ParseAddr(strings.TrimSpace(probe.Server))
		if err != nil {
			invalid("TCP 探针目标必须是 IP 地址")
		} else if IsDisallowedProbeAddr(addr) {
			invalid("TCP 探针目标不能使用回环、未指定或组播地址")
		}
		if probe.Port < 1 || probe.Port > 65535 {
			invalid("TCP 端口必须在 1 至 65535 之间")
		}
		if probe.Domain != "" || probe.QType != "" || len(probe.ExpectIPs) > 0 || len(probe.ExpectText) > 0 || probe.URL != "" || len(probe.ExpectStatus) > 0 || probe.TLSSHA256 != "" || probe.Insecure || len(probe.CIDRs) > 0 {
			invalid("TCP 探针不能包含 DNS、HTTP 或网段字段")
		}
	case "http":
		parsed, err := url.Parse(strings.TrimSpace(probe.URL))
		if err != nil || parsed == nil || !oneOf(strings.ToLower(parsed.Scheme), "http", "https") || parsed.Hostname() == "" || parsed.User != nil || parsed.Fragment != "" {
			invalid("HTTP 探针必须填写有效的 http:// 或 https:// 地址，且不能包含账号或片段")
		} else {
			hostAddr, parseErr := netip.ParseAddr(parsed.Hostname())
			if parseErr != nil {
				invalid("HTTP 探针地址的主机部分必须是 IP 字面量，避免 DNS 路由循环依赖")
			} else if IsDisallowedProbeAddr(hostAddr) {
				invalid("HTTP 探针目标不能使用回环、未指定或组播地址")
			}
			isHTTPS := strings.EqualFold(parsed.Scheme, "https")
			if probe.TLSSHA256 != "" {
				if !isHTTPS {
					invalid("TLS 证书指纹仅适用于 https:// 地址")
				} else if !isHexSHA256(probe.TLSSHA256) {
					invalid("TLS 证书指纹必须是 64 位十六进制 SHA-256")
				}
			}
			if probe.Insecure && !isHTTPS {
				invalid("跳过证书校验仅适用于 https:// 地址")
			}
			if isHTTPS && probe.Insecure && probe.TLSSHA256 == "" && warn != nil {
				warn("跳过 CA 校验且未填写 TLS 证书指纹，在同名私网网关环境下可能误判")
			}
		}
		for _, status := range probe.ExpectStatus {
			if status < 100 || status > 599 {
				invalid("HTTP 期望状态码必须在 100 至 599 之间")
			}
		}
		if probe.Server != "" || probe.Port != 0 || probe.Domain != "" || probe.QType != "" || len(probe.ExpectIPs) > 0 || len(probe.ExpectText) > 0 || len(probe.CIDRs) > 0 {
			invalid("HTTP 探针不能包含 DNS、TCP 或网段字段")
		}
	case "subnet":
		if len(probe.CIDRs) < 1 || len(probe.CIDRs) > 16 {
			invalid("物理网段探针需要 1 至 16 个 CIDR 网段")
		}
		for _, raw := range probe.CIDRs {
			if _, err := netip.ParsePrefix(strings.TrimSpace(raw)); err != nil {
				invalid("无效的 CIDR 网段：" + raw)
			}
		}
		if probe.Server != "" || probe.Port != 0 || probe.Domain != "" || probe.QType != "" || len(probe.ExpectIPs) > 0 || len(probe.ExpectText) > 0 || probe.URL != "" || len(probe.ExpectStatus) > 0 || probe.TLSSHA256 != "" || probe.Insecure {
			invalid("物理网段探针不能包含其他探针字段")
		}
	default:
		invalid("探针类型必须为 dns、tcp、http 或 subnet")
	}
}
