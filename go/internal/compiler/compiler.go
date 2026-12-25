// SPDX-License-Identifier: GPL-3.0-or-later

// Package compiler lowers validated Canonical Intent into one deterministic
// sing-box configuration. Platform adapters provide native inbound fragments
// and generate their operating-system configuration separately.
package compiler

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/netip"
	"sort"
	"strings"

	model "github.com/steer-org/steer/go/internal/intent"
	"github.com/steer-org/steer/go/internal/sources"
)

// BootstrapDNSServerTag is the DNS server compiled from bootstrap. Node and
// DNS server domains are resolved through it, so every sing-box configuration
// that carries compiled outbounds, including temporary probe configurations,
// must define a DNS server with this tag.
const (
	BootstrapDNSServerTag = "steer-dns-bootstrap"
	DefaultClashAPIListen = "127.0.0.1:9099"
)

type Output struct {
	IntentDigest         string         `json:"intent_digest"`
	RuntimeDigest        string         `json:"runtime_digest"`
	RequiredCapabilities []string       `json:"required_capabilities"`
	GeoRuleSets          []GeoRuleSet   `json:"geo_rule_sets"`
	Underlay             Underlay       `json:"underlay"`
	SingBox              map[string]any `json:"sing_box"`
}

type Options struct {
	StateDirectory   string
	GeoDataDirectory string
	GeoDataBaseURL   string
	ClashAPIListen   string // default DefaultClashAPIListen; set "off" to disable
	Target           Target
}

// Target contains sing-box-native fragments selected by one platform adapter.
// It deliberately contains no nftables, routing-table or service-manager plan.
type Target struct {
	// TUNAddresses are interface addresses, retaining host bits (not network prefixes).
	TUNAddresses         []string   `json:"tun_addresses,omitempty"`
	Inbounds             []any      `json:"inbounds"`
	DNSInboundTags       []string   `json:"dns_inbound_tags"`
	DNSCapture           DNSCapture `json:"dns_capture"`
	SniffInboundTags     []string   `json:"sniff_inbound_tags"`
	LocalGeoDirectory    string     `json:"local_geo_directory,omitempty"`
	PrivateRulesFirst    bool       `json:"private_rules_first,omitempty"`
	DirectRouteAddress   []string   `json:"direct_route_address"`
	ICMPDirectFallback   bool       `json:"icmp_direct_fallback,omitempty"`
	RequiredCapabilities []string   `json:"required_capabilities"`
}

// DNSCaptureMode makes the ownership boundary for DNS traffic explicit. A
// dedicated DNS inbound has already classified its traffic; Darwin TUN capture
// must additionally restrict hijacking to TCP/UDP destination port 53.
type DNSCaptureMode string

const (
	DNSCaptureNone            DNSCaptureMode = "none"
	DNSCaptureInboundHijack   DNSCaptureMode = "inbound_hijack"
	DNSCaptureTUNPort53Hijack DNSCaptureMode = "tun_port53_hijack"
)

type DNSCapture struct {
	Mode        DNSCaptureMode `json:"mode"`
	InboundTags []string       `json:"inbound_tags"`
	// Port-53 traffic that reaches TUN without native destination rewriting.
	TUNInboundTags []string `json:"tun_inbound_tags,omitempty"`
}

type DNSPath struct {
	Profile string `json:"profile"`
	Route   string `json:"route"`
	Tag     string `json:"tag"`
}

type GeoRuleSet struct {
	Kind        string `json:"kind"`
	Category    string `json:"category"`
	Tag         string `json:"tag"`
	InitialPath string `json:"initial_path"`
	URL         string `json:"url"`
}

func Compile(intent model.Intent, options Options) Output {
	if options.StateDirectory == "" {
		options.StateDirectory = "/var/lib/steer"
	}
	if options.GeoDataDirectory == "" {
		options.GeoDataDirectory = "/usr/share/steer/geodata-seed"
	}
	if options.GeoDataBaseURL == "" {
		options.GeoDataBaseURL = sources.GeoRules
	}
	if options.ClashAPIListen == "" {
		options.ClashAPIListen = DefaultClashAPIListen
	}
	geoSets := collectGeoRuleSets(intent, options.GeoDataDirectory, options.GeoDataBaseURL)
	dnsPaths := collectDNSPaths(intent)
	underlay := CollectUnderlay(intent)
	output := Output{
		IntentDigest:         IntentDigest(intent),
		RequiredCapabilities: requiredCapabilities(intent, options.Target),
		GeoRuleSets:          geoSets,
		Underlay:             underlay,
	}
	output.SingBox = compileSingBox(expandWireGuardRules(intent), options.Target, dnsPaths, geoSets, underlay, options.StateDirectory, options.ClashAPIListen)
	output.RuntimeDigest = RuntimeDigest(intent, output.SingBox)
	return output
}

// IntentDigest identifies the complete canonical saved document.
func IntentDigest(intent model.Intent) string {
	return digestValue(intent)
}

// RuntimeDigest identifies the runtime projection that is actually activated.
// Probe scalars live in the active Intent even though they are not sing-box
// fields. Subscription metadata, unreferenced node inventory, and container-
// specific filesystem prefixes (cache.db / geodata rule directories) are
// deliberately absent so host-app and System Extension containers agree on the
// exact same digest for identical runtime semantics.
func RuntimeDigest(intent model.Intent, singBox map[string]any) string {
	return digestValue(struct {
		Enabled        bool                 `json:"enabled"`
		ProbeDirect    string               `json:"probe_direct"`
		ProbeProxy     string               `json:"probe_proxy"`
		ProbeSpeedtest string               `json:"probe_speedtest"`
		Bypass         model.Bypass         `json:"bypass,omitempty"`
		SelectorAutos  []model.SelectorAuto `json:"selector_autos,omitempty"`
		SingBox        map[string]any       `json:"sing_box"`
	}{
		Enabled: intent.Main.Enabled, ProbeDirect: intent.Main.ProbeDirectURL,
		ProbeProxy: intent.Main.ProbeProxyURL, ProbeSpeedtest: intent.Main.SpeedtestProxyURL,
		Bypass: intent.Main.Bypass, SelectorAutos: intent.Main.SelectorAutos,
		SingBox: normalizeSingBoxForDigest(singBox),
	})
}

func normalizeSingBoxForDigest(singBox map[string]any) map[string]any {
	if singBox == nil {
		return nil
	}
	var cloned map[string]any
	ensureClone := func() map[string]any {
		if cloned == nil {
			cloned = make(map[string]any, len(singBox))
			for k, v := range singBox {
				cloned[k] = v
			}
		}
		return cloned
	}

	if exp, ok := singBox["experimental"].(map[string]any); ok {
		if cache, ok := exp["cache_file"].(map[string]any); ok {
			if path, ok := cache["path"].(string); ok && (path == "cache.db" || strings.HasSuffix(path, "/cache.db")) {
				expCopy := make(map[string]any, len(exp))
				for k, v := range exp {
					expCopy[k] = v
				}
				cacheCopy := make(map[string]any, len(cache))
				for k, v := range cache {
					cacheCopy[k] = v
				}
				cacheCopy["path"] = "<state>/cache.db"
				expCopy["cache_file"] = cacheCopy
				ensureClone()["experimental"] = expCopy
			}
		}
	}

	if route, ok := singBox["route"].(map[string]any); ok {
		if sets, ok := route["rule_set"].([]any); ok {
			var setsCopy []any
			for i, item := range sets {
				entry, ok := item.(map[string]any)
				if !ok {
					continue
				}
				normPath, pathChanged := normalizeGeoRulePath(entry["path"])
				normInit, initChanged := normalizeGeoRulePath(entry["initial_path"])
				if !pathChanged && !initChanged {
					continue
				}
				if setsCopy == nil {
					setsCopy = append([]any(nil), sets...)
				}
				entryCopy := make(map[string]any, len(entry))
				for k, v := range entry {
					entryCopy[k] = v
				}
				if pathChanged {
					entryCopy["path"] = normPath
				}
				if initChanged {
					entryCopy["initial_path"] = normInit
				}
				setsCopy[i] = entryCopy
			}
			if setsCopy != nil {
				routeCopy := make(map[string]any, len(route))
				for k, v := range route {
					routeCopy[k] = v
				}
				routeCopy["rule_set"] = setsCopy
				ensureClone()["route"] = routeCopy
			}
		}
	}

	if cloned != nil {
		return cloned
	}
	return singBox
}

func normalizeGeoRulePath(raw any) (string, bool) {
	path, ok := raw.(string)
	if !ok || !strings.HasSuffix(path, ".srs") {
		return "", false
	}
	if idx := strings.LastIndex(path, "/rules/"); idx >= 0 {
		return "<geodata>" + path[idx:], true
	}
	return "", false
}

func digestValue(value any) string {
	encoded, _ := json.Marshal(value)
	sum := sha256.Sum256(encoded)
	return hex.EncodeToString(sum[:])
}

func requiredCapabilities(intent model.Intent, target Target) []string {
	capabilities := append([]string{}, target.RequiredCapabilities...)
	for _, tunnel := range intent.WireGuardTunnels {
		if tunnel.Enabled {
			capabilities = append(capabilities, "with_wireguard", "with_gvisor")
		}
	}
	for _, node := range intent.Nodes {
		if !node.Enabled {
			continue
		}
		if node.Type == "hysteria" || node.Type == "hysteria2" || node.Type == "tuic" || node.Transport == "quic" || node.QUIC {
			capabilities = append(capabilities, "with_quic")
		}
		if node.UTLSFingerprint != "" {
			capabilities = append(capabilities, "with_utls")
		}
	}
	for _, profile := range intent.DNSProfiles {
		if !profile.Enabled {
			continue
		}
		if profile.Protocol == "quic" || profile.Protocol == "h3" {
			capabilities = append(capabilities, "dns_quic")
		}
	}
	sort.Strings(capabilities)
	return unique(capabilities)
}

func collectDNSPaths(intent model.Intent) []DNSPath {
	seen := map[string]bool{}
	routes := indexRoutes(intent.Routes)
	var paths []DNSPath
	for _, rule := range intent.Rules {
		if !rule.Enabled {
			continue
		}
		if routes[rule.Route].Kind == "block" {
			continue
		}
		if !rule.Default {
			dnsMatch := compileRuleMatch(rule, true)
			if len(dnsMatch) == 0 || shouldSkipDNSProjection(rule, routes[rule.Route].Kind) {
				continue
			}
		}
		key := rule.DNSProfile + "\x00" + rule.Route
		if seen[key] {
			continue
		}
		seen[key] = true
		paths = append(paths, DNSPath{Profile: rule.DNSProfile, Route: rule.Route, Tag: dnsPathTag(rule.DNSProfile, rule.Route)})
	}
	return paths
}

func collectGeoRuleSets(intent model.Intent, seedDirectory, baseURL string) []GeoRuleSet {
	seen := map[string]bool{}
	var result []GeoRuleSet
	for _, rule := range intent.Rules {
		if !rule.Enabled || rule.Default {
			continue
		}
		for _, expression := range rule.DomainMatch {
			if strings.HasPrefix(expression, "geosite:") {
				addGeoSet(&result, seen, seedDirectory, baseURL, "geosite", strings.TrimPrefix(expression, "geosite:"))
			}
		}
		for _, expression := range rule.IPMatch {
			if strings.HasPrefix(expression, "geoip:") {
				addGeoSet(&result, seen, seedDirectory, baseURL, "geoip", strings.TrimPrefix(expression, "geoip:"))
			}
		}
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Tag < result[j].Tag })
	return result
}

func collectCustomRuleSets(intent model.Intent) []model.RuleSet {
	referenced := map[string]bool{}
	for _, rule := range intent.Rules {
		if !rule.Enabled || rule.Default {
			continue
		}
		for _, rsID := range rule.RuleSet {
			referenced[rsID] = true
		}
	}
	if len(referenced) == 0 {
		return nil
	}
	var result []model.RuleSet
	seen := map[string]bool{}
	for _, rs := range intent.RuleSets {
		if rs.Enabled && referenced[rs.ID] && !seen[rs.ID] {
			seen[rs.ID] = true
			result = append(result, rs)
		}
	}
	sort.Slice(result, func(i, j int) bool { return result[i].ID < result[j].ID })
	return result
}

func addGeoSet(result *[]GeoRuleSet, seen map[string]bool, seedDirectory, baseURL, kind, category string) {
	tag := "steer-" + kind + "-" + category
	if seen[tag] {
		return
	}
	seen[tag] = true
	*result = append(*result, GeoRuleSet{
		Kind: kind, Category: category, Tag: tag,
		InitialPath: strings.TrimRight(seedDirectory, "/") + "/rules/" + tag + ".srs",
		URL:         strings.TrimRight(baseURL, "/") + "/" + tag + ".srs",
	})
}

func compileSingBox(intent model.Intent, target Target, dnsPaths []DNSPath, geoRuleSets []GeoRuleSet, underlay Underlay, stateDirectory, clashListen string) map[string]any {
	profiles := indexDNSProfiles(intent.DNSProfiles)
	routes := indexRoutes(intent.Routes)

	inbounds := append([]any{}, target.Inbounds...)
	sniffInboundTags := append([]string{}, target.SniffInboundTags...)
	for _, proxy := range intent.LocalProxies {
		if !proxy.Enabled {
			continue
		}
		inbound := map[string]any{"type": proxy.Protocol, "tag": localProxyTag(proxy.ID), "listen": proxy.Listen, "listen_port": proxy.ListenPort}
		if proxy.Username != "" {
			inbound["users"] = []any{map[string]any{"username": proxy.Username, "password": proxy.Password}}
		}
		inbounds = append(inbounds, inbound)
		sniffInboundTags = append(sniffInboundTags, localProxyTag(proxy.ID))
	}

	nodes := indexNodes(intent.Nodes)
	outbounds := make([]any, 0, len(intent.Routes))
	for _, route := range intent.Routes {
		if !route.Enabled {
			continue
		}
		switch route.Kind {
		case "direct":
			outbounds = append(outbounds, map[string]any{"type": "direct", "tag": routeTag(route.ID)})
		case "block":
			// Block is a Canonical policy target, not a sing-box outbound.
			// sing-box deprecated the legacy block outbound in 1.11; rules
			// referencing this route are lowered to the reject action below.
			continue
		case "wireguard":
			outbounds = append(outbounds, map[string]any{"type": "selector", "tag": routeTag(route.ID), "outbounds": []string{wireGuardTag(route.Tunnel)}})
		case "selector":
			members := make([]string, len(route.Members))
			for i, id := range route.Members {
				members[i] = routeTag(id)
			}
			if len(members) > 0 {
				smartPolicies := intent.SelectorAutosForTarget(route.ID, false)
				if len(smartPolicies) > 0 {
					outerOutbounds := append([]string(nil), members...)
					outerDefault := members[0]
					for _, autoCfg := range smartPolicies {
						smartTag := RouteSmartPolicyOutboundTag(route.ID, false, autoCfg.ID)
						fallbackTag := members[0]
						if autoCfg.Fallback != "" {
							fallbackTag = routeTag(autoCfg.Fallback)
						}
						outbounds = append(outbounds, map[string]any{
							"type": "selector", "tag": smartTag,
							"outbounds": append([]string(nil), members...), "default": fallbackTag,
							"interrupt_exist_connections": true,
						})
						outerOutbounds = append(outerOutbounds, smartTag)
						if autoCfg.DefaultAuto {
							outerDefault = smartTag
						}
					}
					outbounds = append(outbounds, map[string]any{
						"type": "selector", "tag": routeTag(route.ID),
						"outbounds": outerOutbounds, "default": outerDefault,
						"interrupt_exist_connections": false,
					})
				} else {
					outbounds = append(outbounds, map[string]any{
						"type": "selector", "tag": routeTag(route.ID),
						"outbounds": members, "default": members[0],
						"interrupt_exist_connections": false,
					})
				}
			}
		case "single":
			primarySmarts := intent.SelectorAutosForTarget(route.ID, false)
			udpSmarts := intent.SelectorAutosForTarget(route.ID, true)
			outbounds = append(outbounds, compileRouteOutbounds(route, nodes, intent.Main.ProbeProxyURL, primarySmarts, udpSmarts)...)
		}
	}

	dnsServers := []any{map[string]any{
		"type": intent.Bootstrap.Protocol, "tag": BootstrapDNSServerTag, "server": intent.Bootstrap.Server,
		"server_port": intent.Bootstrap.ServerPort,
	}}
	for _, path := range dnsPaths {
		queryRoute := intent.DNSQueryRoute(path.Profile, path.Route)
		dnsServers = append(dnsServers, compileDNSPath(profiles[path.Profile], routes[queryRoute], path, intent.Bootstrap.Strategy))
	}

	endpoints, wireGuardAccess := compileWireGuard(intent)
	routeRules := append([]any{}, wireGuardAccess...)
	var privateFallback []any
	capture := target.DNSCapture
	if capture.Mode == "" && len(capture.InboundTags) == 0 && len(target.DNSInboundTags) > 0 {
		capture.Mode = DNSCaptureInboundHijack
		capture.InboundTags = append([]string{}, target.DNSInboundTags...)
	}
	switch capture.Mode {
	case DNSCaptureInboundHijack:
		if len(capture.InboundTags) > 0 {
			routeRules = append(routeRules, map[string]any{"inbound": capture.InboundTags, "action": "hijack-dns"})
		}
	case DNSCaptureTUNPort53Hijack:
		if len(capture.InboundTags) > 0 {
			routeRules = append(routeRules, map[string]any{
				"inbound": capture.InboundTags, "network": []string{"tcp", "udp"}, "port": []uint16{53}, "action": "hijack-dns",
			})
		}
	}
	if capture.Mode != DNSCaptureNone && len(capture.TUNInboundTags) > 0 {
		routeRules = append(routeRules, map[string]any{
			"inbound": capture.TUNInboundTags, "network": []string{"tcp", "udp"}, "port": []uint16{53}, "action": "hijack-dns",
		})
	}
	directID := enabledDirectRouteID(intent)
	if target.ICMPDirectFallback && directID != "" {
		routeRules = append(routeRules, compileICMPRules(intent, directID)...)
	}
	if len(target.DirectRouteAddress) > 0 && directID != "" {
		direct := map[string]any{
			"ip_cidr": target.DirectRouteAddress, "action": "route", "outbound": routeTag(directID),
		}
		if len(target.SniffInboundTags) > 0 {
			direct["inbound"] = target.SniffInboundTags
		}
		if target.PrivateRulesFirst || len(endpoints) > 0 {
			privateFallback = append(privateFallback, direct)
		} else {
			routeRules = append(routeRules, direct)
		}
	}
	routeRules = append(routeRules, map[string]any{"inbound": sniffInboundTags, "action": "sniff", "timeout": "300ms"})
	// Keep server unset so sing-box reuses the DNS Router rules below to select
	// the rule-specific (DNS Profile, Route) path. Resolve is a non-final action
	// and sing-box only performs its lookup for domain destinations, leaving the
	// already-addressed TUN path as a no-op before normal route evaluation.
	routeRules = append(routeRules, map[string]any{"inbound": sniffInboundTags, "action": "resolve"})
	if directID != "" {
		var underlayIPs []string
		for _, ip := range append(append([]string{}, underlay.IPv4...), underlay.IPv6...) {
			if addr, err := netip.ParseAddr(ip); err == nil {
				underlayIPs = append(underlayIPs, netip.PrefixFrom(addr, addr.BitLen()).String())
			}
		}
		sort.Strings(underlayIPs)
		if len(underlayIPs) > 0 {
			routeRules = append(routeRules, map[string]any{
				"ip_cidr": unique(underlayIPs), "action": "route", "outbound": routeTag(directID),
			})
		}
		directDomains := append([]string{}, underlay.Domains...)
		directDomains = append(directDomains, underlay.WireGuardDomain...)
		for _, d := range intent.Main.InfraDomains {
			if trimmed := strings.ToLower(strings.TrimSpace(d)); trimmed != "" {
				directDomains = append(directDomains, trimmed)
			}
		}
		sort.Strings(directDomains)
		if len(directDomains) > 0 {
			routeRules = append(routeRules, map[string]any{
				"domain": unique(directDomains), "action": "route", "outbound": routeTag(directID),
			})
		}
	}

	dnsRules := []any{}
	for _, domain := range underlay.WireGuardDomain {
		dnsRules = append(dnsRules, map[string]any{"domain": []string{domain}, "action": "route", "server": BootstrapDNSServerTag, "disable_cache": true})
	}
	if len(underlay.Domains) > 0 {
		dnsRules = append(dnsRules, map[string]any{"domain": underlay.Domains, "action": "route", "server": BootstrapDNSServerTag})
	}

	var defaultRule model.Rule
	for _, rule := range intent.Rules {
		if rule.Enabled && rule.Default {
			defaultRule = rule
			break
		}
	}

	// A subscription's static records precede its own projected DNS rules,
	// never bootstrap or manually configured rules. Subscriptions with no
	// projected rules still contribute their records before the next owner.
	hosts := policyDNSHostRules(intent)
	for i, rule := range intent.Rules {
		dnsRules = append(dnsRules, hosts[i]...)
		if !rule.Enabled || rule.Default {
			continue
		}
		targetRoute := routes[rule.Route]
		if targetRoute.Kind == "block" {
			routeMatch := compileRuleMatch(rule, false)
			routeMatch["action"] = "reject"
			routeRules = append(routeRules, routeMatch)
		} else {
			if len(targetRoute.UDPNodePool()) > 0 && ruleAllowsUDP(rule.Network) {
				if isUDPOnly(rule.Network) {
					udpMatch := compileRuleMatch(rule, false)
					udpMatch["action"] = "route"
					udpMatch["outbound"] = routeUDPTag(rule.Route)
					routeRules = append(routeRules, udpMatch)
				} else {
					udpRule := rule
					udpRule.Network = []string{"udp"}
					udpMatch := compileRuleMatch(udpRule, false)
					udpMatch["action"] = "route"
					udpMatch["outbound"] = routeUDPTag(rule.Route)
					routeRules = append(routeRules, udpMatch)

					routeMatch := compileRuleMatch(rule, false)
					routeMatch["action"] = "route"
					routeMatch["outbound"] = routeTag(rule.Route)
					routeRules = append(routeRules, routeMatch)
				}
			} else {
				routeMatch := compileRuleMatch(rule, false)
				routeMatch["action"] = "route"
				routeMatch["outbound"] = routeTag(rule.Route)
				routeRules = append(routeRules, routeMatch)
			}
		}
		if dnsMatch := compileRuleMatch(rule, true); len(dnsMatch) > 0 {
			if shouldSkipDNSProjection(rule, targetRoute.Kind) {
				continue
			}
			if targetRoute.Kind == "block" {
				dnsMatch["action"] = "reject"
				dnsRules = append(dnsRules, dnsMatch)
			} else {
				if shouldDowngradeECH(rule, targetRoute.Kind, defaultRule.Route) {
					echMatch := combine([]map[string]any{{"query_type": []string{"HTTPS"}}, compileRuleMatch(rule, true)}, "and")
					echMatch["action"] = "predefined"
					echMatch["rcode"] = "NOERROR"
					dnsRules = append(dnsRules, echMatch)
				}
				dnsMatch["action"] = "route"
				dnsMatch["server"] = dnsPathTag(rule.DNSProfile, rule.Route)
				dnsRules = append(dnsRules, dnsMatch)
			}
		}
	}
	dnsRules = append(dnsRules, hosts[len(intent.Rules)]...)
	routeRules = append(routeRules, privateFallback...)
	if len(routes[defaultRule.Route].UDPNodePool()) > 0 {
		routeRules = append(routeRules, map[string]any{
			"network": []string{"udp"}, "action": "route", "outbound": routeUDPTag(defaultRule.Route),
		})
	}
	finalDNS := BootstrapDNSServerTag
	if routes[defaultRule.Route].Kind == "block" {
		dnsRules = append(dnsRules, map[string]any{"action": "reject"})
	} else {
		finalDNS = dnsPathTag(defaultRule.DNSProfile, defaultRule.Route)
	}
	customRuleSets := collectCustomRuleSets(intent)
	ruleSets := []any{}
	if target.LocalGeoDirectory != "" {
		// On macOS the app schedules and validates the entire database.
		// Do not leave a second independent updater inside sing-box.
		for _, rs := range geoRuleSets {
			ruleSets = append(ruleSets, map[string]any{"type": "local", "tag": rs.Tag, "format": "binary", "path": rs.InitialPath})
		}
	} else if len(geoRuleSets) > 0 {
		tags := make([]string, 0, len(geoRuleSets))
		for _, ruleSet := range geoRuleSets {
			tags = append(tags, ruleSet.Tag)
		}
		first := geoRuleSets[0]
		ruleSets = append(ruleSets, map[string]any{
			"type": "remote", "tag": tags, "format": "binary",
			"url": geoTemplate(first.URL, first.Tag), "initial_path": geoTemplate(first.InitialPath, first.Tag),
			"update_interval": "1d",
		})
	}
	for _, rs := range customRuleSets {
		if target.LocalGeoDirectory != "" && rs.SourceSubscription != "" {
			kind, category, ok := strings.Cut(rs.Name, ":")
			if ok && (kind == "geosite" || kind == "geoip") && model.ValidGeoCategory(category) {
				tag := "steer-" + kind + "-" + category
				if rs.URL == sources.GeoRules+"/"+tag+".srs" {
					ruleSets = append(ruleSets, map[string]any{"type": "local", "tag": ruleSetTag(rs.ID), "format": "binary", "path": strings.TrimRight(target.LocalGeoDirectory, "/") + "/rules/" + tag + ".srs"})
					continue
				}
			}
		}
		interval := rs.UpdateInterval
		if interval == "" {
			interval = "24h"
		}
		entry := map[string]any{
			"type":            "remote",
			"tag":             ruleSetTag(rs.ID),
			"format":          rs.Format,
			"url":             rs.URL,
			"update_interval": interval,
		}
		if detourRoute, ok := routes[rs.Detour]; ok && rs.Detour != "" && needsDetour(detourRoute) {
			entry["http_client"] = map[string]any{
				"detour": routeTag(rs.Detour),
			}
		}
		ruleSets = append(ruleSets, entry)
	}
	if len(intent.Main.DNSGroups) > 0 {
		dnsServers, dnsRules, finalDNS = lowerDNSGroups(intent, dnsServers, dnsRules, finalDNS)
	}
	dnsOptions := map[string]any{
		"servers": dnsServers, "rules": dnsRules, "final": finalDNS,
		"cache_capacity": intent.Main.DNSCacheCapacity, "reverse_mapping": true,
	}
	if intent.Main.DNSOptimisticCache {
		dnsOptions["optimistic"] = true
	}
	finalRoute := routeTag(defaultRule.Route)
	if routes[defaultRule.Route].Kind == "block" {
		routeRules = append(routeRules, map[string]any{"action": "reject"})
		if directID != "" {
			finalRoute = routeTag(directID)
		}
	}
	defaultResolver := clean(map[string]any{"server": BootstrapDNSServerTag, "strategy": intent.Bootstrap.Strategy})
	routeOptions := map[string]any{
		"rules": routeRules, "rule_set": ruleSets, "final": finalRoute,
		"default_domain_resolver": defaultResolver,
	}
	if intent.Main.DefaultInterface != "" {
		routeOptions["default_interface"] = intent.Main.DefaultInterface
	} else {
		routeOptions["auto_detect_interface"] = true
	}
	result := map[string]any{
		"log":       map[string]any{"level": intent.Main.LogLevel, "timestamp": true},
		"dns":       dnsOptions,
		"inbounds":  inbounds,
		"outbounds": outbounds,
		"route":     routeOptions,
	}
	if len(endpoints) > 0 {
		result["endpoints"] = endpoints
	}
	if len(geoRuleSets) > 0 || len(customRuleSets) > 0 {
		result["http_clients"] = []any{map[string]any{"tag": "steer-geodata"}}
		routeOptions["default_http_client"] = "steer-geodata"
	}
	experimental := map[string]any{}
	if len(geoRuleSets) > 0 || len(customRuleSets) > 0 || intent.Main.DNSCachePersist || (stateDirectory != "" && hasSelectorOutbound(outbounds)) {
		cacheFile := map[string]any{
			"enabled": true, "path": strings.TrimRight(stateDirectory, "/") + "/cache.db", "cache_id": "steer",
		}
		if intent.Main.DNSCachePersist {
			cacheFile["store_dns"] = true
		}
		experimental["cache_file"] = cacheFile
	}
	if clashListen != "" && clashListen != "off" {
		experimental["clash_api"] = map[string]any{
			"external_controller": clashListen,
		}
	}
	if len(experimental) > 0 {
		result["experimental"] = experimental
	}
	return result
}

func hasSelectorOutbound(outbounds []any) bool {
	for _, raw := range outbounds {
		if m, ok := raw.(map[string]any); ok && m["type"] == "selector" {
			return true
		}
	}
	return false
}

func geoTemplate(value, tag string) string {
	return strings.TrimSuffix(value, tag+".srs") + "{tag}.srs"
}

func compileNode(node model.Node) map[string]any {
	result := map[string]any{"type": node.Type, "tag": nodeTag(node.ID)}
	if node.Type != "tor" {
		result["server"] = node.Server
		if len(node.ServerPorts) > 0 {
			result["server_ports"] = node.ServerPorts
		} else {
			result["server_port"] = node.ServerPort
		}
		if resolver := nodeDomainResolver(node); resolver != nil {
			result["domain_resolver"] = resolver
		}
	}
	switch node.Type {
	case "socks":
		if node.Username != "" {
			result["username"] = node.Username
		}
		if node.Password != "" {
			result["password"] = node.Password
		}
	case "http":
		result["username"], result["password"] = node.Username, node.Password
		if tls := compileTLSIfConfigured(node); tls != nil {
			result["tls"] = tls
		}
	case "shadowsocks":
		result["method"], result["password"] = node.Method, node.Password
		if node.Plugin != "" {
			result["plugin"], result["plugin_opts"] = node.Plugin, node.PluginOptions
		}
	case "vmess":
		result["uuid"] = node.UUID
		if node.Security != "" {
			result["security"] = node.Security
		}
		if node.AlterID != 0 {
			result["alter_id"] = node.AlterID
		}
		if node.Network != "" {
			result["network"] = node.Network
		}
		if node.PacketEncoding != "" {
			result["packet_encoding"] = node.PacketEncoding
		}
		if tls := compileTLSIfConfigured(node); tls != nil {
			result["tls"] = tls
		}
		if transport := compileTransport(node); transport != nil {
			result["transport"] = transport
		}
	case "vless":
		result["uuid"], result["flow"], result["packet_encoding"] = node.UUID, node.Flow, node.PacketEncoding
		if tls := compileTLSIfConfigured(node); tls != nil {
			result["tls"] = tls
		}
		if transport := compileTransport(node); transport != nil {
			result["transport"] = transport
		}
	case "trojan":
		result["password"] = node.Password
		if tls := compileTLSIfConfigured(node); tls != nil {
			result["tls"] = tls
		}
		if transport := compileTransport(node); transport != nil {
			result["transport"] = transport
		}
	case "hysteria":
		result["auth_str"], result["hop_interval"], result["up_mbps"], result["down_mbps"] = node.Password, node.HopInterval, node.UpMbps, node.DownMbps
		result["tls"] = compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, "", "", node.ALPN)
		if node.ObfsPassword != "" {
			result["obfs"] = node.ObfsPassword
		}
	case "shadowtls":
		result["version"], result["password"] = node.Version, node.Password
		result["tls"] = compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, "", "", node.ALPN)
	case "tuic":
		result["uuid"] = node.UUID
		if node.Password != "" {
			result["password"] = node.Password
		}
		result["congestion_control"] = node.CongestionControl
		if node.UDPRelayMode != "" {
			result["udp_relay_mode"] = node.UDPRelayMode
		} else if node.UDPOverStream {
			result["udp_over_stream"] = true
		}
		result["zero_rtt_handshake"], result["heartbeat"] = node.ZeroRTTHandshake, node.Heartbeat
		result["tls"] = compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, "", "", node.ALPN)
	case "hysteria2":
		result["password"], result["hop_interval"], result["up_mbps"], result["down_mbps"] = node.Password, node.HopInterval, node.UpMbps, node.DownMbps
		result["tls"] = compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, "", "", node.ALPN)
		if node.ObfsType != "" {
			result["obfs"] = map[string]any{"type": node.ObfsType, "password": node.ObfsPassword}
		}
	case "anytls":
		result["password"] = node.Password
		result["tls"] = compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, "", "", node.ALPN)
	case "naive":
		result["username"], result["password"] = node.Username, node.Password
		if node.InsecureConcurrency != 0 {
			result["insecure_concurrency"] = node.InsecureConcurrency
		}
		if node.QUIC {
			result["quic"] = true
		}
		if node.QUICCongestionControl != "" {
			result["quic_congestion_control"] = node.QUICCongestionControl
		}
		result["tls"] = compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, "", "", node.ALPN)
	case "ssh":
		result["user"], result["password"] = node.Username, node.Password
		if node.PrivateKey != "" {
			result["private_key"] = node.PrivateKey
		}
		if len(node.HostKeyAlgorithms) > 0 {
			result["host_key_algorithms"] = node.HostKeyAlgorithms
		}
		if node.HostKey != "" {
			result["host_key"] = []string{node.HostKey}
		}
	case "tor":
		if node.ExecutablePath != "" {
			result["executable_path"] = node.ExecutablePath
		}
		if len(node.ExtraArgs) > 0 {
			result["extra_args"] = node.ExtraArgs
		}
		if node.DataDirectory != "" {
			result["data_directory"] = node.DataDirectory
		}
	}
	return clean(result)
}

// nodeDomainResolver pins the address strategy used to resolve one node's
// server domain. Without a node strategy, and for IP literal servers, the
// outbound keeps using route.default_domain_resolver (bootstrap.strategy).
// An explicit resolver also makes sing-box resolve the domain locally when
// the route has a detour, instead of handing the name to the detour outbound.
func nodeDomainResolver(node model.Node) map[string]any {
	if node.DomainStrategy == "" {
		return nil
	}
	if _, err := netip.ParseAddr(node.Server); err == nil {
		return nil
	}
	return map[string]any{"server": BootstrapDNSServerTag, "strategy": node.DomainStrategy}
}

// CompileNodeOutbound exposes the same typed lowering used by the final config
// for temporary node diagnostics such as speed tests.
func CompileNodeOutbound(node model.Node) map[string]any { return compileNode(node) }

func NodeOutboundTag(id string) string { return nodeTag(id) }

func RouteOutboundTag(id string) string { return routeTag(id) }

func RouteGroupOutboundTag(id string, udp bool) string {
	if udp {
		return routeUDPTag(id)
	}
	return routeTag(id)
}

func RouteMemberOutboundTag(routeID, nodeID string, udp bool) string {
	if udp {
		return routeUDPMemberTag(routeID, nodeID)
	}
	return routeMemberTag(routeID, nodeID)
}

func RouteURLTestOutboundTag(id string, udp bool) string {
	if udp {
		return routeUDPAutoTag(id)
	}
	return routeAutoTag(id)
}

func RouteSmartOutboundTag(id string, udp bool) string {
	if udp {
		return routeUDPSmartTag(id)
	}
	return routeSmartTag(id)
}

func RouteSmartPolicyOutboundTag(id string, udp bool, policyID string) string {
	base := RouteSmartOutboundTag(id, udp)
	if policyID == "" {
		return base
	}
	return base + "-" + policyID
}

// CompileRouteChainOutbounds returns only the target single-node Route and its
// detour ancestry. Callers must validate the Intent before using the result.
func CompileRouteChainOutbounds(intent model.Intent, routeID string) []any {
	routes := indexRoutes(intent.Routes)
	included := map[string]bool{}
	for current := routeID; current != "" && !included[current]; {
		route, exists := routes[current]
		if !exists || !route.Enabled || route.Kind != "single" {
			return nil
		}
		included[current] = true
		current = route.Detour
	}
	nodes := indexNodes(intent.Nodes)
	outbounds := make([]any, 0, len(included))
	for _, route := range intent.Routes {
		if included[route.ID] {
			outbounds = append(outbounds, compileRouteOutbounds(route, nodes, intent.Main.ProbeProxyURL, nil, nil)...)
		}
	}
	return outbounds
}

func compileRouteOutbounds(route model.Route, nodes map[string]model.Node, probeURL string, primarySmarts, udpSmarts []model.SelectorAuto) []any {
	autoDefault := route.Selection == "auto"
	result := compileNodePool(route.ID, false, route.Detour, probeURL, route.PrimaryNodes(), nodes, autoDefault, primarySmarts, routeTag, routeMemberTag, routeAutoTag)
	result = append(result, compileNodePool(route.ID, true, route.Detour, probeURL, route.UDPNodePool(), nodes, autoDefault, udpSmarts, routeUDPTag, routeUDPMemberTag, routeUDPAutoTag)...)
	return result
}

func compileNodePool(
	routeID string,
	udp bool,
	detour, probeURL string,
	nodeIDs []string,
	nodes map[string]model.Node,
	autoDefault bool,
	smartCfgs []model.SelectorAuto,
	singleTag func(string) string,
	memberTag func(string, string) string,
	autoTag func(string) string,
) []any {
	if len(nodeIDs) == 0 {
		return nil
	}
	if len(nodeIDs) == 1 {
		outbound := compileNode(nodes[nodeIDs[0]])
		outbound["tag"] = singleTag(routeID)
		if detour != "" {
			outbound["detour"] = routeTag(detour)
		}
		return []any{outbound}
	}
	result := make([]any, 0, len(nodeIDs)+2+len(smartCfgs))
	memberTags := make([]string, 0, len(nodeIDs))
	memberTagByID := make(map[string]string, len(nodeIDs))
	for _, nodeID := range nodeIDs {
		tag := memberTag(routeID, nodeID)
		outbound := compileNode(nodes[nodeID])
		outbound["tag"] = tag
		if detour != "" {
			outbound["detour"] = routeTag(detour)
		}
		result = append(result, outbound)
		memberTags = append(memberTags, tag)
		memberTagByID[nodeID] = tag
	}
	auto := autoTag(routeID)
	urltest := map[string]any{
		"type":      "urltest",
		"tag":       auto,
		"outbounds": memberTags,
		"interval":  "3m",
		"tolerance": 50,
	}
	if probeURL != "" {
		urltest["url"] = probeURL
	}
	outerOutbounds := append(append([]string{}, memberTags...), auto)
	defaultTag := memberTags[0]
	if autoDefault {
		defaultTag = auto
	}
	result = append(result, urltest)
	if len(smartCfgs) > 0 {
		smartOutbounds := append(append([]string{}, memberTags...), auto)
		for _, smartCfg := range smartCfgs {
			smart := RouteSmartPolicyOutboundTag(routeID, udp, smartCfg.ID)
			fallbackTag := auto
			if smartCfg.Fallback == model.SelectorAutoURLTestTarget {
				fallbackTag = auto
			} else if tag, ok := memberTagByID[smartCfg.Fallback]; ok {
				fallbackTag = tag
			} else if len(memberTags) > 0 {
				fallbackTag = memberTags[0]
			}
			result = append(result, map[string]any{
				"type":                        "selector",
				"tag":                         smart,
				"outbounds":                   append([]string(nil), smartOutbounds...),
				"default":                     fallbackTag,
				"interrupt_exist_connections": true,
			})
			outerOutbounds = append(outerOutbounds, smart)
			if smartCfg.DefaultAuto {
				defaultTag = smart
			}
		}
	}
	result = append(result, map[string]any{
		"type":                        "selector",
		"tag":                         singleTag(routeID),
		"outbounds":                   outerOutbounds,
		"default":                     defaultTag,
		"interrupt_exist_connections": false,
	})
	return result
}

func compileTLSIfConfigured(node model.Node) map[string]any {
	if node.TLSServerName == "" && len(node.ALPN) == 0 && node.RealityPublicKey == "" && node.RealityShortID == "" && !node.Insecure && node.UTLSFingerprint == "" {
		return nil
	}
	return compileTLS(node.TLSServerName, node.Insecure, node.UTLSFingerprint, node.RealityPublicKey, node.RealityShortID, node.ALPN)
}

func compileTransport(node model.Node) map[string]any {
	switch node.Transport {
	case "", "tcp", "raw":
		return nil
	case "ws":
		result := map[string]any{"type": "ws", "path": node.TransportPath}
		if node.TransportHost != "" {
			result["headers"] = map[string]any{"Host": []string{node.TransportHost}}
		}
		return result
	case "grpc":
		return map[string]any{"type": "grpc", "service_name": node.ServiceName}
	case "http":
		result := map[string]any{"type": "http", "path": node.TransportPath}
		if node.TransportHost != "" {
			result["host"] = []string{node.TransportHost}
		}
		return result
	case "quic":
		return map[string]any{"type": "quic"}
	default:
		return nil
	}
}

func compileTLS(serverName string, insecure bool, fingerprint, publicKey, shortID string, alpn []string) map[string]any {
	result := map[string]any{"enabled": true, "server_name": serverName, "insecure": insecure}
	if len(alpn) > 0 {
		result["alpn"] = append([]string(nil), alpn...)
	}
	if fingerprint != "" {
		result["utls"] = map[string]any{"enabled": true, "fingerprint": fingerprint}
	}
	if publicKey != "" || shortID != "" {
		result["reality"] = map[string]any{"enabled": true, "public_key": publicKey, "short_id": shortID}
	}
	return clean(result)
}

func needsDetour(route model.Route) bool {
	return route.Kind == "single" || route.Kind == "wireguard" || route.Kind == "selector"
}

func compileDNSPath(profile model.DNSProfile, route model.Route, path DNSPath, defaultStrategy string) map[string]any {
	result := map[string]any{"type": profile.Protocol, "tag": path.Tag, "server": profile.Server, "server_port": profile.ServerPort}
	if needsDetour(route) {
		result["detour"] = routeTag(route.ID)
	}
	if _, err := netip.ParseAddr(profile.Server); err != nil {
		strategy := profile.DomainStrategy
		if strategy == "" {
			strategy = defaultStrategy
		}
		result["domain_resolver"] = clean(map[string]any{"server": BootstrapDNSServerTag, "strategy": strategy})
	}
	if profile.Protocol == "tls" || profile.Protocol == "https" || profile.Protocol == "quic" || profile.Protocol == "h3" {
		result["tls"] = map[string]any{"enabled": true, "server_name": profile.TLSServerName, "insecure": profile.Insecure}
	}
	if profile.Protocol == "https" || profile.Protocol == "h3" {
		result["path"] = profile.Path
	}
	return clean(result)
}

func compileRuleMatch(rule model.Rule, dns bool) map[string]any {
	groups := []map[string]any{}
	if len(rule.Inbound) > 0 {
		values := make([]string, len(rule.Inbound))
		for i, value := range rule.Inbound {
			values[i] = localProxyTag(value)
		}
		groups = append(groups, map[string]any{"inbound": values})
	}
	if len(rule.SourceMACAddress) > 0 {
		values := make([]string, len(rule.SourceMACAddress))
		for i, address := range rule.SourceMACAddress {
			values[i] = strings.ToLower(address)
		}
		groups = append(groups, map[string]any{"source_mac_address": values})
	}
	if len(rule.RuleSet) > 0 {
		tags := make([]string, len(rule.RuleSet))
		for i, id := range rule.RuleSet {
			tags[i] = ruleSetTag(id)
		}
		groups = append(groups, map[string]any{"rule_set": tags})
	}
	if len(rule.DomainMatch) > 0 {
		groups = append(groups, compileDomainGroup(rule.DomainMatch))
	}
	if !dns && len(rule.IPMatch) > 0 {
		groups = append(groups, compileIPGroup(rule.IPMatch))
	}
	if len(rule.SourceIPCIDR) > 0 {
		groups = append(groups, map[string]any{"source_ip_cidr": rule.SourceIPCIDR})
	}
	if !dns {
		if len(rule.Network) > 0 {
			groups = append(groups, map[string]any{"network": rule.Network})
		}
		if len(rule.Protocol) > 0 {
			groups = append(groups, map[string]any{"protocol": rule.Protocol})
		}
		if portGroup := compilePortGroup(rule.Port, rule.PortRange); len(portGroup) > 0 {
			groups = append(groups, portGroup)
		}
	}
	return combine(groups, "and")
}

func compilePortGroup(ports []int, portRanges []string) map[string]any {
	groups := []map[string]any{}
	if len(ports) > 0 {
		groups = append(groups, map[string]any{"port": ports})
	}
	if len(portRanges) > 0 {
		groups = append(groups, map[string]any{"port_range": portRanges})
	}
	return combine(groups, "or")
}

func shouldSkipDNSProjection(rule model.Rule, routeKind string) bool {
	if len(model.DNSProjectionUnsupportedConditions(rule)) == 0 {
		return false
	}
	return routeKind == "block" || (len(rule.DomainMatch) == 0 && len(rule.RuleSet) == 0)
}

func compileDomainGroup(expressions []string) map[string]any {
	groups := []map[string]any{}
	fields := map[string][]string{}
	for _, expression := range expressions {
		field, value := "domain_keyword", expression
		switch {
		case strings.HasPrefix(expression, "full:"):
			field, value = "domain", strings.TrimPrefix(expression, "full:")
		case strings.HasPrefix(expression, "domain:"):
			field, value = "domain_suffix", strings.TrimPrefix(expression, "domain:")
		case strings.HasPrefix(expression, "regexp:"):
			field, value = "domain_regex", strings.TrimPrefix(expression, "regexp:")
		case strings.HasPrefix(expression, "geosite:"):
			field, value = "rule_set", "steer-geosite-"+strings.TrimPrefix(expression, "geosite:")
		}
		fields[field] = append(fields[field], value)
	}
	keys := sortedKeys(fields)
	for _, field := range keys {
		groups = append(groups, map[string]any{field: fields[field]})
	}
	return combine(groups, "or")
}

func compileIPGroup(expressions []string) map[string]any {
	fields := map[string][]string{}
	for _, expression := range expressions {
		if strings.HasPrefix(expression, "geoip:") {
			fields["rule_set"] = append(fields["rule_set"], "steer-geoip-"+strings.TrimPrefix(expression, "geoip:"))
		} else {
			fields["ip_cidr"] = append(fields["ip_cidr"], expression)
		}
	}
	groups := []map[string]any{}
	for _, field := range sortedKeys(fields) {
		groups = append(groups, map[string]any{field: fields[field]})
	}
	return combine(groups, "or")
}

func combine(groups []map[string]any, mode string) map[string]any {
	if len(groups) == 0 {
		return map[string]any{}
	}
	if len(groups) == 1 {
		return groups[0]
	}
	rules := make([]any, len(groups))
	for index, group := range groups {
		rules[index] = group
	}
	return map[string]any{"type": "logical", "mode": mode, "rules": rules}
}

func clean(value map[string]any) map[string]any {
	for key, item := range value {
		switch typed := item.(type) {
		case string:
			if typed == "" {
				delete(value, key)
			}
		case bool:
			if !typed {
				delete(value, key)
			}
		case int:
			if typed == 0 {
				delete(value, key)
			}
		case []string:
			if len(typed) == 0 {
				delete(value, key)
			}
		case map[string]any:
			value[key] = clean(typed)
			if len(value[key].(map[string]any)) == 0 {
				delete(value, key)
			}
		}
	}
	return value
}

func indexDNSProfiles(values []model.DNSProfile) map[string]model.DNSProfile {
	result := map[string]model.DNSProfile{}
	for _, value := range values {
		result[value.ID] = value
	}
	return result
}
func indexRoutes(values []model.Route) map[string]model.Route {
	result := map[string]model.Route{}
	for _, value := range values {
		result[value.ID] = value
	}
	return result
}
func indexNodes(values []model.Node) map[string]model.Node {
	result := map[string]model.Node{}
	for _, value := range values {
		result[value.ID] = value
	}
	return result
}
func indexRuleSets(values []model.RuleSet) map[string]model.RuleSet {
	result := map[string]model.RuleSet{}
	for _, value := range values {
		result[value.ID] = value
	}
	return result
}
func enabledDirectRouteID(intent model.Intent) string {
	for _, route := range intent.Routes {
		if route.Enabled && route.Kind == "direct" {
			return route.ID
		}
	}
	return ""
}

func routeTag(id string) string                { return "steer-route-" + id }
func routeMemberTag(route, node string) string { return "steer-route-" + route + "-node-" + node }
func routeAutoTag(id string) string            { return "steer-route-" + id + "-auto" }
func routeSmartTag(id string) string           { return "steer-route-" + id + "-smart" }
func routeUDPTag(id string) string             { return "steer-route-" + id + "-udp" }
func routeUDPMemberTag(route, node string) string {
	return "steer-route-" + route + "-udp-node-" + node
}
func routeUDPAutoTag(id string) string        { return "steer-route-" + id + "-udp-auto" }
func routeUDPSmartTag(id string) string       { return "steer-route-" + id + "-udp-smart" }
func nodeTag(id string) string                { return "steer-node-" + id }
func LocalProxyInboundTag(id string) string   { return localProxyTag(id) }
func localProxyTag(id string) string          { return "steer-local-" + id }
func ruleSetTag(id string) string             { return "steer-ruleset-" + id }
func dnsPathTag(profile, route string) string { return "steer-dns-" + profile + "-via-" + route }

func RuleSetOutboundTag(id string) string { return ruleSetTag(id) }

func shouldDowngradeECH(rule model.Rule, targetRouteKind, defaultRouteID string) bool {
	if (len(rule.DomainMatch) == 0 && len(rule.RuleSet) == 0) || rule.Route == defaultRouteID {
		return false
	}
	if len(rule.DomainMatch) == 0 {
		return targetRouteKind != "direct" && targetRouteKind != "block"
	}
	return !isLocalOrCNDomainMatch(rule.DomainMatch)
}

func isLocalOrCNDomainMatch(expressions []string) bool {
	if len(expressions) == 0 {
		return false
	}
	for _, expr := range expressions {
		lower := strings.ToLower(strings.TrimSpace(expr))
		switch lower {
		case "geosite:cn", "geosite:geolocation-cn", "geosite:private", "geosite:apple-cn", "geosite:google-cn",
			"domain:lan", "full:lan", "domain:local", "domain:home.arpa":
			continue
		default:
			if strings.HasSuffix(lower, ".lan") || strings.HasSuffix(lower, ".local") {
				continue
			}
			return false
		}
	}
	return true
}

func ruleAllowsUDP(networks []string) bool {
	if len(networks) == 0 {
		return true
	}
	for _, n := range networks {
		if n == "udp" {
			return true
		}
	}
	return false
}

func isUDPOnly(networks []string) bool {
	return len(networks) == 1 && networks[0] == "udp"
}
func sortedKeys[V any](values map[string]V) []string {
	result := make([]string, 0, len(values))
	for key := range values {
		result = append(result, key)
	}
	sort.Strings(result)
	return result
}
func unique(values []string) []string {
	result := values[:0]
	for _, value := range values {
		if len(result) == 0 || result[len(result)-1] != value {
			result = append(result, value)
		}
	}
	return result
}
