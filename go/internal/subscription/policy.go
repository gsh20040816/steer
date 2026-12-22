// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/gsh20040816/steer/go/internal/geodata"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/sources"
	"go4.org/netipx"
)

// UpdateOptions extends subscription.Update with full policy synchronization
// capabilities while keeping node-only subscriptions side-effect-free on the
// Saved configuration file.
type UpdateOptions struct {
	FollowBusinessDNS bool
	LocalSource       *LocalSource
	DownloadClient    DownloadClient
	ExclusivePolicy   bool
	AllowWireGuard    bool
	AllowDNSHosts     bool
	AvailableGeo      map[string]bool
	SaveConfig        func(config model.Intent) error
}

// AvailableGeoFromDirectory reads the installed geodata manifest when present
// and returns a set of "geosite:<cat>" and "geoip:<cat>" keys. When the
// directory is empty, nil is returned so callers keep syntactic geo category
// matching. When a non-empty directory has no readable manifest, an empty
// non-nil map is returned so policy sync materializes remote .srs rule-sets
// instead of emitting local geo references that platform validation would reject.
func AvailableGeoFromDirectory(geoDataDirectory string) map[string]bool {
	if strings.TrimSpace(geoDataDirectory) == "" {
		return nil
	}
	manifest, err := geodata.ReadManifest(geoDataDirectory)
	if err != nil {
		return map[string]bool{}
	}
	available := make(map[string]bool, len(manifest.Rules))
	for _, item := range manifest.Rules {
		available[item.Kind+":"+item.Category] = true
	}
	return available
}

// StripSubscriptionNodes removes attached NodeStore entries so a configuration
// can be persisted without triggering SUBSCRIPTION_NODE_IN_CONFIG.
func StripSubscriptionNodes(value model.Intent) model.Intent {
	out := value
	manual := make([]model.Node, 0, len(value.Nodes))
	for _, node := range value.Nodes {
		if node.SourceSubscription == "" && node.SourceFingerprint == "" && !node.PinnedStale {
			manual = append(manual, node)
		}
	}
	out.Nodes = manual
	return out
}

// PruneOrphanPolicyObjects removes policy-synced routes, rule-sets, DNS
// profiles, WireGuard tunnels, and rules owned by subscriptions that were
// deleted or switched away from mode=="policy". If the Default rule's target
// route or DNS profile was owned by a removed policy subscription, it is
// restored to a valid manual target.
func PruneOrphanPolicyObjects(config model.Intent) (model.Intent, bool) {
	activePolicy := make(map[string]bool, len(config.Subscriptions))
	for _, sub := range config.Subscriptions {
		if sub.Mode == "policy" {
			activePolicy[sub.ID] = true
		}
	}

	keepOwner := func(owner string) bool {
		return owner == "" || activePolicy[owner]
	}

	changed := false
	out := config
	for i, sub := range config.Subscriptions {
		if sub.Mode != "policy" && len(sub.DNSHosts) != 0 {
			if !changed {
				out.Subscriptions = slices.Clone(config.Subscriptions)
			}
			out.Subscriptions[i].DNSHosts = nil
			changed = true
		}
	}

	if len(config.WireGuardTunnels) > 0 {
		wgs := make([]model.WireGuardTunnel, 0, len(config.WireGuardTunnels))
		for _, item := range config.WireGuardTunnels {
			if keepOwner(item.SourceSubscription) {
				wgs = append(wgs, item)
			} else {
				changed = true
			}
		}
		out.WireGuardTunnels = wgs
	}

	if len(config.RuleSets) > 0 {
		sets := make([]model.RuleSet, 0, len(config.RuleSets))
		for _, item := range config.RuleSets {
			if keepOwner(item.SourceSubscription) {
				sets = append(sets, item)
			} else {
				changed = true
			}
		}
		out.RuleSets = sets
	}

	routes := make([]model.Route, 0, len(config.Routes))
	removedRouteIDs := map[string]bool{}
	directRouteID := ""
	for _, item := range config.Routes {
		if keepOwner(item.SourceSubscription) || item.Kind == "direct" || item.Kind == "block" {
			if !keepOwner(item.SourceSubscription) {
				item.SourceSubscription = ""
				changed = true
			}
			routes = append(routes, item)
			if item.Enabled && item.Kind == "direct" && directRouteID == "" {
				directRouteID = item.ID
			}
		} else {
			if item.ID != "" {
				removedRouteIDs[item.ID] = true
			}
			changed = true
		}
	}
	out.Routes = routes

	dnsProfiles := make([]model.DNSProfile, 0, len(config.DNSProfiles))
	removedDNSIDs := map[string]bool{}
	firstEnabledDNS := ""
	for _, item := range config.DNSProfiles {
		if keepOwner(item.SourceSubscription) {
			if removedRouteIDs[item.QueryRoute] {
				item.QueryRoute = directRouteID
				changed = true
			}
			dnsProfiles = append(dnsProfiles, item)
			if item.Enabled && firstEnabledDNS == "" {
				firstEnabledDNS = item.ID
			}
		} else {
			if item.ID != "" {
				removedDNSIDs[item.ID] = true
			}
			changed = true
		}
	}
	defaultNeedsFallbackDNS := false
	for _, item := range config.Rules {
		if item.Default && removedDNSIDs[item.DNSProfile] {
			defaultNeedsFallbackDNS = true
			break
		}
	}
	if firstEnabledDNS == "" && defaultNeedsFallbackDNS {
		fallbackServer := "1.1.1.1"
		if _, err := netip.ParseAddr(config.Bootstrap.Server); err == nil {
			fallbackServer = config.Bootstrap.Server
		}
		fallbackID := uniqueSimpleID("dns_default", collectUsedIDs(out))
		dnsProfiles = append(dnsProfiles, model.DNSProfile{
			ID:         fallbackID,
			Enabled:    true,
			Name:       "Default DNS",
			Protocol:   "udp",
			Server:     fallbackServer,
			ServerPort: 53,
		})
		firstEnabledDNS = fallbackID
		changed = true
	}
	out.DNSProfiles = dnsProfiles

	rules := make([]model.Rule, 0, len(config.Rules))
	for _, item := range config.Rules {
		if item.Default {
			if !keepOwner(item.SourceSubscription) {
				item.SourceSubscription = ""
				changed = true
			}
			if removedRouteIDs[item.Route] && directRouteID != "" {
				item.Route = directRouteID
				changed = true
			}
			if removedDNSIDs[item.DNSProfile] && firstEnabledDNS != "" {
				item.DNSProfile = firstEnabledDNS
				changed = true
			}
			rules = append(rules, item)
			continue
		}
		if keepOwner(item.SourceSubscription) {
			rules = append(rules, item)
		} else {
			changed = true
		}
	}
	out.Rules = rules

	return out, changed
}

type singBoxFullConfig struct {
	Proxies     json.RawMessage      `json:"proxies"` // never treat a Mihomo document as a rule source
	DNS         *singBoxDNSSection   `json:"dns"`
	HTTPClients []singBoxHTTPClient  `json:"http_clients"`
	Endpoints   []json.RawMessage    `json:"endpoints"`
	Outbounds   []json.RawMessage    `json:"outbounds"`
	Route       *singBoxRouteSection `json:"route"`
}

type singBoxHTTPClient struct {
	Tag    string `json:"tag"`
	Detour string `json:"detour"`
}

type singBoxDNSSection struct {
	Servers []singBoxDNSServer `json:"servers"`
	Rules   []singBoxDNSRule   `json:"rules"`
	Final   string             `json:"final"`
}

type singBoxDNSServer struct {
	Tag             string      `json:"tag"`
	Type            string      `json:"type"`
	Server          string      `json:"server"`
	ServerPort      int         `json:"server_port"`
	Path            string      `json:"path"`
	Detour          string      `json:"detour"`
	Address         string      `json:"address"`
	AddressDetour   string      `json:"address_detour"`
	Strategy        string      `json:"strategy"`
	AddressStrategy string      `json:"address_strategy"`
	TLS             *singBoxTLS `json:"tls"`

	Predefined json.RawMessage `json:"predefined"`
}

type singBoxDNSRule struct {
	IPAcceptAny      bool             `json:"-"`
	Type             string           `json:"type"`
	Mode             string           `json:"mode"`
	Rules            []singBoxDNSRule `json:"rules"`
	Invert           bool             `json:"invert"`
	Action           string           `json:"action"`
	Server           string           `json:"server"`
	Domain           stringOrSlice    `json:"domain"`
	DomainSuffix     stringOrSlice    `json:"domain_suffix"`
	DomainKeyword    stringOrSlice    `json:"domain_keyword"`
	DomainRegex      stringOrSlice    `json:"domain_regex"`
	RuleSet          stringOrSlice    `json:"rule_set"`
	UnsupportedMatch bool             `json:"-"`
}

var allowedSingBoxDNSRuleKeys = map[string]bool{
	"type": true, "mode": true, "rules": true, "invert": true,
	"action": true, "server": true, "strategy": true,
	"disable_cache": true, "rewrite_ttl": true, "client_subnet": true,
	"domain": true, "domain_suffix": true, "domain_keyword": true, "domain_regex": true,
	"rule_set": true,
}

func (r *singBoxDNSRule) UnmarshalJSON(data []byte) error {
	type alias singBoxDNSRule
	var decoded alias
	if err := json.Unmarshal(data, &decoded); err != nil {
		return err
	}
	var rawFields map[string]json.RawMessage
	if err := json.Unmarshal(data, &rawFields); err != nil {
		return err
	}
	for k, rawVal := range rawFields {
		if k == "ip_accept_any" && string(rawVal) == "true" {
			decoded.IPAcceptAny = true
			continue
		}
		if allowedSingBoxDNSRuleKeys[k] {
			continue
		}
		trimmed := strings.TrimSpace(string(rawVal))
		if trimmed == "" || trimmed == "null" || trimmed == "false" || trimmed == "[]" || trimmed == `""` {
			continue
		}
		decoded.UnsupportedMatch = true
		break
	}
	*r = singBoxDNSRule(decoded)
	return nil
}

type singBoxRouteSection struct {
	RuleSet           []singBoxRuleSetEntry `json:"rule_set"`
	Rules             []singBoxRouteRule    `json:"rules"`
	Final             string                `json:"final"`
	DefaultHTTPClient string                `json:"default_http_client"`
}

type singBoxRuleSetEntry struct {
	Type           string          `json:"type"`
	Tag            stringOrSlice   `json:"tag"`
	Format         string          `json:"format"`
	Path           string          `json:"path"`
	URL            string          `json:"url"`
	DownloadDetour string          `json:"download_detour"`
	HTTPClient     json.RawMessage `json:"http_client"`
	UpdateInterval string          `json:"update_interval"`
}

type singBoxRouteRule struct {
	Type             string             `json:"type"`
	Mode             string             `json:"mode"`
	Rules            []singBoxRouteRule `json:"rules"`
	Invert           bool               `json:"invert"`
	Action           string             `json:"action"`
	Outbound         string             `json:"outbound"`
	ClashMode        string             `json:"clash_mode"`
	Domain           stringOrSlice      `json:"domain"`
	DomainSuffix     stringOrSlice      `json:"domain_suffix"`
	DomainKeyword    stringOrSlice      `json:"domain_keyword"`
	DomainRegex      stringOrSlice      `json:"domain_regex"`
	IPCIDR           stringOrSlice      `json:"ip_cidr"`
	IPIsPrivate      bool               `json:"ip_is_private"`
	SourceIPCIDR     stringOrSlice      `json:"source_ip_cidr"`
	Network          stringOrSlice      `json:"network"`
	Protocol         stringOrSlice      `json:"protocol"`
	Port             intOrSlice         `json:"port"`
	PortRange        stringOrSlice      `json:"port_range"`
	RuleSet          stringOrSlice      `json:"rule_set"`
	UnsupportedMatch bool               `json:"-"`
}

var allowedSingBoxRouteRuleKeys = map[string]bool{
	// Structural and action fields
	"type": true, "mode": true, "rules": true, "invert": true,
	"action": true, "outbound": true, "clash_mode": true,
	// Non-matching route action options
	"strategy": true, "override_address": true, "override_port": true,
	"udp_disable_domain_unmapping": true, "udp_connect": true, "udp_timeout": true,
	"tls_fragment": true, "tls_record_fragment": true, "tls_fragment_fallback_delay": true,
	// Supported match conditions
	"domain": true, "domain_suffix": true, "domain_keyword": true, "domain_regex": true,
	"ip_cidr": true, "ip_is_private": true, "source_ip_cidr": true,
	"network": true, "protocol": true, "port": true, "port_range": true, "rule_set": true,
}

func (r *singBoxRouteRule) UnmarshalJSON(data []byte) error {
	type alias singBoxRouteRule
	var decoded alias
	if err := json.Unmarshal(data, &decoded); err != nil {
		return err
	}
	var rawFields map[string]json.RawMessage
	if err := json.Unmarshal(data, &rawFields); err != nil {
		return err
	}
	for k, rawVal := range rawFields {
		if allowedSingBoxRouteRuleKeys[k] {
			continue
		}
		trimmed := strings.TrimSpace(string(rawVal))
		if trimmed == "" || trimmed == "null" || trimmed == "false" || trimmed == "[]" || trimmed == `""` {
			continue
		}
		decoded.UnsupportedMatch = true
		break
	}
	*r = singBoxRouteRule(decoded)
	return nil
}

type singBoxWireGuardEndpoint struct {
	Type       string                 `json:"type"`
	Tag        string                 `json:"tag"`
	Address    stringOrSlice          `json:"address"`
	PrivateKey string                 `json:"private_key"`
	ListenPort int                    `json:"listen_port"`
	MTU        int                    `json:"mtu"`
	Peers      []singBoxWireGuardPeer `json:"peers"`
	// Legacy sing-box wireguard outbound single-peer fields:
	Server        string          `json:"server"`
	ServerPort    int             `json:"server_port"`
	PeerPublicKey string          `json:"peer_public_key"`
	PreSharedKey  string          `json:"pre_shared_key"`
	Reserved      json.RawMessage `json:"reserved"`
}

type singBoxWireGuardPeer struct {
	Address                     string          `json:"address"`
	Server                      string          `json:"server"`
	Port                        int             `json:"port"`
	ServerPort                  int             `json:"server_port"`
	PublicKey                   string          `json:"public_key"`
	PreSharedKey                string          `json:"pre_shared_key"`
	AllowedIPs                  stringOrSlice   `json:"allowed_ips"`
	PersistentKeepaliveInterval json.RawMessage `json:"persistent_keepalive_interval"`
}

type singBoxGroupOutbound struct {
	Type      string   `json:"type"`
	Tag       string   `json:"tag"`
	Outbounds []string `json:"outbounds"`
	Default   string   `json:"default"`
}

type stringOrSlice []string

func (s *stringOrSlice) UnmarshalJSON(data []byte) error {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" || trimmed == "null" {
		*s = nil
		return nil
	}
	if strings.HasPrefix(trimmed, "[") {
		var list []string
		if err := json.Unmarshal(data, &list); err != nil {
			return err
		}
		*s = list
		return nil
	}
	var single string
	if err := json.Unmarshal(data, &single); err != nil {
		return err
	}
	if single != "" {
		*s = []string{single}
	}
	return nil
}

type intOrSlice []int

func (s *intOrSlice) UnmarshalJSON(data []byte) error {
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" || trimmed == "null" {
		*s = nil
		return nil
	}
	if strings.HasPrefix(trimmed, "[") {
		var list []int
		if err := json.Unmarshal(data, &list); err != nil {
			// Accept stringified integers in arrays too.
			var rawList []any
			if err2 := json.Unmarshal(data, &rawList); err2 != nil {
				return err
			}
			for _, item := range rawList {
				switch v := item.(type) {
				case float64:
					list = append(list, int(v))
				case string:
					if parsed, convErr := strconv.Atoi(strings.TrimSpace(v)); convErr == nil {
						list = append(list, parsed)
					}
				}
			}
		}
		*s = list
		return nil
	}
	var single int
	if err := json.Unmarshal(data, &single); err == nil {
		*s = []int{single}
		return nil
	}
	var singleStr string
	if err := json.Unmarshal(data, &singleStr); err == nil {
		if parsed, convErr := strconv.Atoi(strings.TrimSpace(singleStr)); convErr == nil {
			*s = []int{parsed}
			return nil
		}
	}
	return fmt.Errorf("invalid port value")
}

type policySyncResult struct {
	Candidate   model.Intent
	MergedNodes []model.Node
	ParseResult ParseResult
}

func applyPolicySubscription(
	base model.Intent,
	configured model.Subscription,
	rawBody string,
	oldNodes []model.Node,
	opts UpdateOptions,
) (policySyncResult, error) {
	trimmed := strings.TrimSpace(rawBody)
	if !strings.HasPrefix(trimmed, "{") {
		return policySyncResult{}, fmt.Errorf("policy subscription requires a sing-box JSON document")
	}
	var doc singBoxFullConfig
	if err := json.Unmarshal([]byte(trimmed), &doc); err != nil {
		return policySyncResult{}, fmt.Errorf("policy subscription requires a valid sing-box JSON document: %w", err)
	}
	if doc.Proxies != nil {
		return policySyncResult{}, fmt.Errorf("policy subscription requires a sing-box JSON document")
	}
	if doc.Route == nil && len(doc.Outbounds) == 0 && len(doc.Endpoints) == 0 {
		return policySyncResult{}, fmt.Errorf("policy subscription requires a sing-box JSON document with outbounds or route rules")
	}

	parsed := ParseResult{Nodes: []model.Node{}}
	recordPolicySkip := func(scheme, code, detail string) {
		parsed.Skipped++
		parsed.SkippedReasons = append(parsed.SkippedReasons, SkippedReason{
			Scheme: scheme,
			Code:   code,
			Detail: detail,
		})
	}

	// Build base candidate with this subscription's previous policy objects removed,
	// so usedIDs reflects only manual objects and other subscriptions' objects.
	stripped := removeSubscriptionPolicyObjects(base, configured.ID)
	if opts.ExclusivePolicy {
		if doc.Route == nil || (len(doc.Route.Rules) == 0 && doc.Route.Final == "") {
			return policySyncResult{}, fmt.Errorf("missing rule source route section")
		}
		// Transfer ownership only inside this candidate. A failed download,
		// dependency check or validation leaves the last working policy intact.
		stripped.Subscriptions = slices.Clone(stripped.Subscriptions)
		for i, sub := range stripped.Subscriptions {
			if sub.ID != configured.ID && sub.Mode == "policy" {
				stripped = removeSubscriptionPolicyObjects(stripped, sub.ID)
				stripped.Subscriptions[i].DNSHosts = nil
			}
		}
	}
	usedIDs := collectUsedIDs(stripped)

	directRouteID := findRouteByKind(stripped.Routes, "direct")
	blockRouteID := findRouteByKind(stripped.Routes, "block")
	var syncedRoutes []model.Route
	if blockRouteID == "" {
		blockID := policyObjectID(configured.ID, "rt", "block", usedIDs)
		syncedRoutes = append(syncedRoutes, model.Route{
			ID:                 blockID,
			Enabled:            true,
			Name:               "Block",
			Kind:               "block",
			SourceSubscription: configured.ID,
		})
		blockRouteID = blockID
	}

	// 1. Parse concrete proxy nodes & group outbounds.
	type concreteOutboundEntry struct {
		tag    string
		scheme string
		detour string
		node   model.Node
	}
	type legacyWGEntry struct {
		fallbackTag string
		raw         json.RawMessage
	}
	var concreteEntries []concreteOutboundEntry
	var rawGroups []singBoxGroupOutbound
	var legacyWGOutbounds []legacyWGEntry
	outboundTagToRouteID := map[string]string{}
	routeKindByID := map[string]string{}
	for _, r := range stripped.Routes {
		if r.ID != "" {
			routeKindByID[r.ID] = r.Kind
		}
	}
	if blockRouteID != "" {
		routeKindByID[blockRouteID] = "block"
	}

	declaredOutboundTags := map[string]bool{}
	firstDeclaredOutboundTag := ""
	for outIdx, rawEntry := range doc.Outbounds {
		var peek struct {
			Type   string `json:"type"`
			Tag    string `json:"tag"`
			Detour string `json:"detour"`
		}
		if err := json.Unmarshal(rawEntry, &peek); err != nil {
			recordPolicySkip("singbox", "INVALID_PAYLOAD", "Invalid sing-box outbound entry")
			continue
		}
		kind := strings.ToLower(strings.TrimSpace(peek.Type))
		tag := strings.TrimSpace(peek.Tag)
		if tag == "" && kind != "dns" {
			tag = strconv.Itoa(outIdx)
		}
		detourTag := strings.TrimSpace(peek.Detour)
		if tag != "" && kind != "dns" {
			declaredOutboundTags[tag] = true
		}
		if firstDeclaredOutboundTag == "" && kind != "dns" && tag != "" {
			firstDeclaredOutboundTag = tag
		}
		switch kind {
		case "direct":
			if tag != "" && directRouteID != "" {
				outboundTagToRouteID[tag] = directRouteID
			}
			continue
		case "block":
			if tag != "" && blockRouteID != "" {
				outboundTagToRouteID[tag] = blockRouteID
			}
			continue
		case "dns":
			continue
		case "selector", "urltest":
			var grp singBoxGroupOutbound
			if err := json.Unmarshal(rawEntry, &grp); err == nil {
				grp.Tag = firstNonEmptyText(grp.Tag, tag)
				if grp.Tag != "" {
					rawGroups = append(rawGroups, grp)
				}
			}
			continue
		case "wireguard":
			legacyWGOutbounds = append(legacyWGOutbounds, legacyWGEntry{fallbackTag: tag, raw: rawEntry})
			continue
		}

		node, err := parseSingBoxOutbound(rawEntry)
		scheme := kind
		if scheme == "" {
			scheme = "unknown"
		}
		beforeLen := len(parsed.Nodes)
		appendParsedNode(&parsed, node, err, scheme+"://")
		if len(parsed.Nodes) > beforeLen {
			concreteEntries = append(concreteEntries, concreteOutboundEntry{
				tag:    tag,
				scheme: scheme,
				detour: detourTag,
				node:   parsed.Nodes[beforeLen],
			})
		}
	}

	// Merge nodes against manual/other-subscription routes (stripped.Routes has
	// already removed this subscription's previous policy routes).
	mergedNodes := oldNodes
	if configured.AppliesNodes() {
		mergedNodes = Merge(configured.ID, oldNodes, parsed.Nodes, stripped.Routes)
	}
	for _, node := range mergedNodes {
		usedIDs[node.ID] = true
	}
	nodeIDByFingerprint := make(map[string]string, len(mergedNodes))
	for _, node := range mergedNodes {
		if node.Enabled && !node.PinnedStale && node.SourceFingerprint != "" {
			nodeIDByFingerprint[node.SourceFingerprint] = node.ID
		}
	}
	if !configured.AppliesNodes() {
		// Prefer this feed's nodes. For separately maintained rules, reuse
		// matching nodes by exact configuration, never by display name.
		for _, node := range base.Nodes {
			if !node.Enabled || node.PinnedStale || node.SourceSubscription == configured.ID {
				continue
			}
			fp := Fingerprint(node)
			if nodeIDByFingerprint[fp] == "" {
				nodeIDByFingerprint[fp] = node.ID
			}
		}
		for _, n := range parsed.Nodes {
			if nodeIDByFingerprint[Fingerprint(n)] == "" {
				return policySyncResult{}, fmt.Errorf("policy needs unavailable subscription nodes")
			}
		}
	}
	concreteNodeIDByTag := make(map[string]string, len(concreteEntries))
	disabledNodeTags := map[string]bool{}
	concreteNameByTag := make(map[string]string, len(concreteEntries))
	concreteDetourByTag := make(map[string]string, len(concreteEntries))
	concreteSchemeByTag := make(map[string]string, len(concreteEntries))
	unusableDetourNodeIDs := map[string]bool{}
	for _, entry := range concreteEntries {
		id := nodeIDByFingerprint[Fingerprint(entry.node)]
		if entry.tag == "" {
			if entry.detour != "" && id != "" {
				unusableDetourNodeIDs[id] = true
			}
			continue
		}
		concreteDetourByTag[entry.tag] = entry.detour
		if id != "" {
			concreteNodeIDByTag[entry.tag] = id
			concreteNameByTag[entry.tag] = entry.node.Name
			concreteSchemeByTag[entry.tag] = entry.scheme
		} else {
			// Merge keeps the local enabled flag of a parsed, fresh node.
			// An unknown or malformed outbound must not qualify as disabled.
			disabledNodeTags[entry.tag] = true
		}
	}

	// 2. Parse WireGuard endpoints (on platforms supporting WireGuard).
	var syncedWGTunnels []model.WireGuardTunnel
	localWGAccess := make(map[string]model.WireGuardTunnel)
	for _, old := range base.WireGuardTunnels {
		if old.SourceSubscription == configured.ID && len(old.Access) > 0 {
			localWGAccess[old.ID] = old
		}
	}
	skippedWGTags := map[string]bool{}
	var allRawEndpoints []legacyWGEntry
	for epIdx, rawEP := range doc.Endpoints {
		allRawEndpoints = append(allRawEndpoints, legacyWGEntry{
			fallbackTag: strconv.Itoa(epIdx),
			raw:         rawEP,
		})
	}
	allRawEndpoints = append(allRawEndpoints, legacyWGOutbounds...)
	for _, epEntry := range allRawEndpoints {
		var ep singBoxWireGuardEndpoint
		if err := json.Unmarshal(epEntry.raw, &ep); err != nil {
			continue
		}
		if strings.ToLower(strings.TrimSpace(ep.Type)) != "wireguard" {
			continue
		}
		tag := firstNonEmptyText(ep.Tag, epEntry.fallbackTag, "wireguard")
		declaredOutboundTags[tag] = true
		if firstDeclaredOutboundTag == "" {
			firstDeclaredOutboundTag = tag
		}
		if !opts.AllowWireGuard {
			skippedWGTags[tag] = true
			recordPolicySkip("wireguard", "UNSUPPORTED_SCHEME", "Managed WireGuard tunnels currently require macOS")
			continue
		}
		wgTunnel, err := convertSingBoxWireGuard(ep, configured.ID, tag, usedIDs)
		if err != nil {
			skippedWGTags[tag] = true
			recordPolicySkip("wireguard", "INVALID_PAYLOAD", "Invalid WireGuard endpoint configuration")
			continue
		}
		if old, ok := localWGAccess[wgTunnel.ID]; ok {
			wgTunnel.Access = retainedWireGuardAccess(old, wgTunnel)
			if len(wgTunnel.Access) < len(old.Access) {
				recordPolicySkip("wireguard", "LOCAL_ACCESS_REVIEW", "Local access requires review after a tunnel identity or source routing change")
			}
		}
		wgRouteID := policyObjectID(configured.ID, "rt", "wg:"+tag, usedIDs)
		syncedWGTunnels = append(syncedWGTunnels, wgTunnel)
		syncedRoutes = append(syncedRoutes, model.Route{
			ID:                 wgRouteID,
			Enabled:            true,
			Name:               tag,
			Kind:               "wireguard",
			Tunnel:             wgTunnel.ID,
			SourceSubscription: configured.ID,
		})
		routeKindByID[wgRouteID] = "wireguard"
		outboundTagToRouteID[tag] = wgRouteID
	}

	// Register built-in direct/block aliases only when no declared outbound or
	// endpoint explicitly claimed that tag.
	if directRouteID != "" {
		for _, alias := range []string{"direct", "DIRECT"} {
			if !declaredOutboundTags[alias] {
				outboundTagToRouteID[alias] = directRouteID
			}
		}
	}
	if blockRouteID != "" {
		for _, alias := range []string{"block", "reject", "REJECT"} {
			if !declaredOutboundTags[alias] {
				outboundTagToRouteID[alias] = blockRouteID
			}
		}
	}

	if configured.AppliesNodes() && len(parsed.Nodes) == 0 && len(syncedWGTunnels) == 0 {
		return policySyncResult{}, fmt.Errorf("subscription contains no valid nodes")
	}
	if len(parsed.Nodes) > 0 && len(nodeIDByFingerprint) == 0 && len(syncedWGTunnels) == 0 {
		return policySyncResult{}, fmt.Errorf("all proxy nodes in subscription are disabled")
	}

	// 3. Topologically resolve concrete detours and selector/urltest outbound groups -> Routes.
	groupsByTag := make(map[string]singBoxGroupOutbound, len(rawGroups))
	for _, grp := range rawGroups {
		groupsByTag[grp.Tag] = grp
	}
	// A manual group with an explicit direct or WireGuard member needs a
	// route selector. Pure proxy groups retain node-pool and URL-test behavior.
	// Classify against declared leaves, before any aliases are flattened.
	routeSelectors := map[string]bool{}
	for _, grp := range rawGroups {
		// Only the macOS policy adapter currently persists route members.
		if !opts.AllowWireGuard || !strings.EqualFold(strings.TrimSpace(grp.Type), "selector") || len(grp.Outbounds) < 2 {
			continue
		}
		if _, claimed := outboundTagToRouteID[grp.Tag]; claimed {
			continue
		}
		mixed := false
		for _, raw := range grp.Outbounds {
			tag := strings.TrimSpace(raw)
			kind := routeKindByID[outboundTagToRouteID[tag]]
			// Block is an action, not an outbound. Preserve the existing
			// fallback for groups unavailable on the target platform.
			if kind == "block" || skippedWGTags[tag] {
				mixed = false
				break
			}
			if kind == "direct" || kind == "wireguard" {
				mixed = true
			}
		}
		routeSelectors[grp.Tag] = mixed
	}

	// A selector may only contain leaf routes and proxy pools. Before using
	// the declared default of an unrepresentable group, check every branch,
	// including alternatives the legacy default resolver would never visit.
	type selectorPlan struct {
		target   string // empty only for a locally disabled target
		hasRoute bool
	}
	plans := map[string]selectorPlan{}
	planning := map[string]bool{}
	fixedSelectors := map[string]string{}
	var planSelector func(string) (selectorPlan, bool)
	planSelector = func(tag string) (selectorPlan, bool) {
		if plan, ok := plans[tag]; ok {
			return plan, true
		}
		if planning[tag] {
			return selectorPlan{}, false
		}
		planning[tag] = true
		defer delete(planning, tag)
		grp, group := groupsByTag[tag]
		if !group {
			if detour := concreteDetourByTag[tag]; detour != "" {
				if _, ok := planSelector(detour); !ok {
					return selectorPlan{}, false
				}
			}
			if disabledNodeTags[tag] {
				return selectorPlan{}, true
			}
			leaf := outboundTagToRouteID[tag] != ""
			if !leaf && concreteNodeIDByTag[tag] == "" {
				return selectorPlan{}, false
			}
			plans[tag] = selectorPlan{target: tag, hasRoute: leaf}
			return plans[tag], true
		}
		if len(grp.Outbounds) == 0 {
			return selectorPlan{}, false
		}
		selected := firstNonEmptyText(grp.Default, grp.Outbounds[0])
		var plan selectorPlan
		seen := map[string]bool{}
		seenRoutes := map[string]bool{}
		nested, unavailable, anyEnabled := false, false, false
		for _, raw := range grp.Outbounds {
			member := strings.TrimSpace(raw)
			if member == "" || seen[member] {
				return selectorPlan{}, false
			}
			seen[member] = true
			if id := outboundTagToRouteID[member]; id != "" {
				if seenRoutes[id] {
					return selectorPlan{}, false
				}
				seenRoutes[id] = true
			}
			child, ok := planSelector(member)
			if !ok {
				return selectorPlan{}, false
			}
			if member == selected {
				plan.target = child.target
			}
			if _, isGroup := groupsByTag[member]; isGroup && child.hasRoute {
				nested = true
			}
			plan.hasRoute = plan.hasRoute || child.hasRoute
			unavailable = unavailable || child.target == ""
			anyEnabled = anyEnabled || child.target != ""
		}
		if !seen[selected] {
			return selectorPlan{}, false
		}
		if strings.EqualFold(strings.TrimSpace(grp.Type), "urltest") {
			if anyEnabled {
				plan.target = tag
			}
		} else if plan.target != "" && !plan.hasRoute {
			plan.target = tag // preserve the proxy pool, including auto selection
		}
		if routeSelectors[tag] && (nested || unavailable) {
			if plan.target == "" {
				return selectorPlan{}, false
			}
			fixedSelectors[tag] = plan.target
		}
		plans[tag] = plan
		return plan, true
	}
	for _, grp := range rawGroups {
		if routeSelectors[grp.Tag] {
			if _, ok := planSelector(grp.Tag); !ok {
				return policySyncResult{}, fmt.Errorf("policy route selector %q has an invalid member or default", grp.Tag)
			}
		}
	}
	type resolvedGroupTarget struct {
		nonProxyRouteID string
		detourRouteID   string
		skippedWG       bool
		autoSelect      bool
		nodeIDs         []string
	}
	groupMemo := make(map[string]resolvedGroupTarget, len(rawGroups)+len(concreteEntries))
	reportedBadDetour := map[string]bool{}
	var resolveTag func(rawTag string, visiting map[string]bool) (resolvedGroupTarget, bool)
	var ensureRouteForTag func(rawTag string, visiting map[string]bool) (string, bool, bool)

	resolveDetourTag := func(detourTag string, visiting map[string]bool) (string, bool, bool) {
		detourTag = strings.TrimSpace(detourTag)
		if detourTag == "" {
			return "", false, true
		}
		if rID, ok := outboundTagToRouteID[detourTag]; ok && rID == directRouteID {
			return "", false, true
		}
		rID, cyc, ok := ensureRouteForTag(detourTag, visiting)
		if !ok {
			return "", cyc, false
		}
		if rID == directRouteID {
			return "", cyc, true
		}
		if routeKindByID[rID] != "single" {
			return "", cyc, false
		}
		return rID, cyc, true
	}

	resolveTag = func(rawTag string, visiting map[string]bool) (resolvedGroupTarget, bool) {
		tag := strings.TrimSpace(rawTag)
		if tag == "" {
			return resolvedGroupTarget{}, false
		}
		if cached, ok := groupMemo[tag]; ok {
			return cached, false
		}
		if nodeID, ok := concreteNodeIDByTag[tag]; ok {
			dt := concreteDetourByTag[tag]
			if dt == "" {
				out := resolvedGroupTarget{nodeIDs: []string{nodeID}}
				groupMemo[tag] = out
				return out, false
			}
			if visiting[tag] {
				return resolvedGroupTarget{}, true
			}
			visiting[tag] = true
			detourRouteID, cyc, valid := resolveDetourTag(dt, visiting)
			delete(visiting, tag)
			if !valid {
				unusableDetourNodeIDs[nodeID] = true
				if !reportedBadDetour[tag] {
					reportedBadDetour[tag] = true
					sch := firstNonEmptyText(concreteSchemeByTag[tag], "proxy")
					recordPolicySkip(sch, "UNSUPPORTED_PARAMETER", "Skipped outbound with unresolvable or unsupported detour")
				}
				if !cyc {
					groupMemo[tag] = resolvedGroupTarget{}
				}
				return resolvedGroupTarget{}, cyc
			}
			out := resolvedGroupTarget{nodeIDs: []string{nodeID}, detourRouteID: detourRouteID}
			if !cyc {
				groupMemo[tag] = out
			}
			return out, cyc
		}
		// Nested node pools use the declared default of a mixed group,
		// independent of whether that group's own route was built first.
		if rID, ok := outboundTagToRouteID[tag]; ok && !routeSelectors[tag] {
			return resolvedGroupTarget{nonProxyRouteID: rID}, false
		}
		if skippedWGTags[tag] {
			return resolvedGroupTarget{skippedWG: true}, false
		}
		grp, ok := groupsByTag[tag]
		if !ok {
			return resolvedGroupTarget{}, false
		}
		if visiting[tag] {
			return resolvedGroupTarget{}, true
		}
		visiting[tag] = true
		defer delete(visiting, tag)

		hadCycle := false
		isSelector := strings.EqualFold(strings.TrimSpace(grp.Type), "selector")
		isURLTest := strings.EqualFold(strings.TrimSpace(grp.Type), "urltest")
		selectedTag := strings.TrimSpace(grp.Default)
		if selectedTag == "" && isSelector && len(grp.Outbounds) > 0 {
			selectedTag = strings.TrimSpace(grp.Outbounds[0])
		}

		var pinnedDetour string
		pinnedDetourSet := false
		if isSelector && selectedTag != "" {
			selectedRes, cyc := resolveTag(selectedTag, visiting)
			if cyc {
				hadCycle = true
			}
			if len(selectedRes.nodeIDs) == 0 && (selectedRes.nonProxyRouteID != "" || selectedRes.skippedWG) {
				out := resolvedGroupTarget{
					nonProxyRouteID: selectedRes.nonProxyRouteID,
					skippedWG:       selectedRes.skippedWG,
				}
				if !hadCycle {
					groupMemo[tag] = out
				}
				return out, hadCycle
			}
			// Keep automatic selection strictly scoped to the selected URL-test
			// group's own node pool rather than merging manual-only alternatives.
			if len(selectedRes.nodeIDs) > 0 && selectedRes.autoSelect {
				out := resolvedGroupTarget{
					nodeIDs:       selectedRes.nodeIDs,
					detourRouteID: selectedRes.detourRouteID,
					autoSelect:    true,
				}
				if !hadCycle {
					groupMemo[tag] = out
				}
				return out, hadCycle
			}
			if len(selectedRes.nodeIDs) > 0 {
				pinnedDetour = selectedRes.detourRouteID
				pinnedDetourSet = true
			}
		}

		var orderedMembers []string
		seenMemberTags := map[string]bool{}
		addMemberTag := func(m string) {
			m = strings.TrimSpace(m)
			if m != "" && !seenMemberTags[m] {
				seenMemberTags[m] = true
				orderedMembers = append(orderedMembers, m)
			}
		}
		if selectedTag != "" {
			addMemberTag(selectedTag)
		}
		for _, member := range grp.Outbounds {
			addMemberTag(member)
		}

		var orderedNodes []string
		seenNodeIDs := map[string]bool{}
		firstNonProxyRouteID := ""
		anySkippedWG := false
		heterogeneousURLTestDetour := false
		for _, memberTag := range orderedMembers {
			res, cyc := resolveTag(memberTag, visiting)
			if cyc {
				hadCycle = true
			}
			if len(res.nodeIDs) > 0 {
				if !pinnedDetourSet {
					pinnedDetour = res.detourRouteID
					pinnedDetourSet = true
				} else if res.detourRouteID != pinnedDetour {
					if isURLTest {
						heterogeneousURLTestDetour = true
						break
					}
					continue
				}
				for _, id := range res.nodeIDs {
					if id != "" && !seenNodeIDs[id] {
						seenNodeIDs[id] = true
						orderedNodes = append(orderedNodes, id)
					}
				}
			}
			if firstNonProxyRouteID == "" && res.nonProxyRouteID != "" {
				firstNonProxyRouteID = res.nonProxyRouteID
			}
			if res.skippedWG {
				anySkippedWG = true
			}
		}
		if heterogeneousURLTestDetour {
			if !reportedBadDetour["grp:"+tag] {
				reportedBadDetour["grp:"+tag] = true
				recordPolicySkip("group", "UNSUPPORTED_PARAMETER", "Skipped urltest group mixing heterogeneous detours")
			}
			if !hadCycle {
				groupMemo[tag] = resolvedGroupTarget{}
			}
			return resolvedGroupTarget{}, hadCycle
		}

		var out resolvedGroupTarget
		if len(orderedNodes) > 0 {
			out = resolvedGroupTarget{
				nodeIDs:       orderedNodes,
				detourRouteID: pinnedDetour,
				autoSelect:    isURLTest,
			}
		} else {
			out = resolvedGroupTarget{
				nonProxyRouteID: firstNonProxyRouteID,
				skippedWG:       anySkippedWG,
			}
		}
		if !hadCycle {
			groupMemo[tag] = out
		}
		return out, hadCycle
	}

	ensureRouteForTag = func(rawTag string, visiting map[string]bool) (string, bool, bool) {
		tag := strings.TrimSpace(rawTag)
		if tag == "" {
			return "", false, false
		}
		if skippedWGTags[tag] {
			return "", false, false
		}
		if routeID, ok := outboundTagToRouteID[tag]; ok {
			return routeID, false, true
		}
		if grp, isGrp := groupsByTag[tag]; isGrp {
			if routeSelectors[tag] {
				if visiting[tag] {
					return "", true, false
				}
				visiting[tag] = true
				defer delete(visiting, tag)
				if target := fixedSelectors[tag]; target != "" {
					id, cyc, ok := ensureRouteForTag(target, visiting)
					if !ok || cyc {
						return "", cyc, false
					}
					recordPolicySkip("group", "SELECTOR_DEFAULT_ONLY", fmt.Sprintf("Selector %q uses its declared default %q because a member is nested or disabled", tag, target))
					outboundTagToRouteID[tag] = id
					return id, false, true
				}
				selected := strings.TrimSpace(grp.Default)
				members := make([]string, 0, len(grp.Outbounds))
				seen := make(map[string]bool, len(grp.Outbounds))
				for _, raw := range grp.Outbounds {
					member := strings.TrimSpace(raw)
					id, cyc, ok := ensureRouteForTag(member, visiting)
					if !ok || cyc || seen[id] || routeKindByID[id] == "selector" || routeKindByID[id] == "block" {
						return "", cyc, false
					}
					seen[id] = true
					if member == selected {
						members = append([]string{id}, members...)
					} else {
						members = append(members, id)
					}
				}
				id := policyObjectID(configured.ID, "rt", tag, usedIDs)
				syncedRoutes = append(syncedRoutes, model.Route{
					ID: id, Enabled: true, Name: tag, Kind: "selector", Members: members,
					SourceSubscription: configured.ID,
				})
				routeKindByID[id] = "selector"
				outboundTagToRouteID[tag] = id
				return id, false, true
			}
			res, cyc := resolveTag(grp.Tag, visiting)
			if len(res.nodeIDs) == 0 {
				if res.nonProxyRouteID != "" {
					outboundTagToRouteID[grp.Tag] = res.nonProxyRouteID
					return res.nonProxyRouteID, cyc, true
				}
				if res.skippedWG {
					skippedWGTags[grp.Tag] = true
				}
				return "", cyc, false
			}
			if existingID, ok := outboundTagToRouteID[grp.Tag]; ok {
				return existingID, cyc, true
			}
			routeID := policyObjectID(configured.ID, "rt", grp.Tag, usedIDs)
			route := model.Route{
				ID:                 routeID,
				Enabled:            true,
				Name:               grp.Tag,
				Kind:               "single",
				Detour:             res.detourRouteID,
				SourceSubscription: configured.ID,
			}
			if len(res.nodeIDs) == 1 {
				route.Node = res.nodeIDs[0]
			} else {
				route.Nodes = res.nodeIDs
				if res.autoSelect {
					route.Selection = "auto"
				}
			}
			syncedRoutes = append(syncedRoutes, route)
			routeKindByID[routeID] = "single"
			outboundTagToRouteID[grp.Tag] = routeID
			return routeID, cyc, true
		}
		if _, isConcrete := concreteNodeIDByTag[tag]; isConcrete {
			res, cyc := resolveTag(tag, visiting)
			if len(res.nodeIDs) == 0 {
				return "", cyc, false
			}
			if existingID, ok := outboundTagToRouteID[tag]; ok {
				return existingID, cyc, true
			}
			routeID := policyObjectID(configured.ID, "rt", "node:"+tag, usedIDs)
			name := firstNonEmptyText(concreteNameByTag[tag], tag)
			syncedRoutes = append(syncedRoutes, model.Route{
				ID:                 routeID,
				Enabled:            true,
				Name:               name,
				Kind:               "single",
				Node:               res.nodeIDs[0],
				Detour:             res.detourRouteID,
				SourceSubscription: configured.ID,
			})
			routeKindByID[routeID] = "single"
			outboundTagToRouteID[tag] = routeID
			return routeID, cyc, true
		}
		return "", false, false
	}

	for _, grp := range rawGroups {
		if _, _, ok := ensureRouteForTag(grp.Tag, map[string]bool{}); routeSelectors[grp.Tag] && !ok {
			return policySyncResult{}, fmt.Errorf("policy route selector %q has an invalid member or default", grp.Tag)
		}
	}
	for _, entry := range concreteEntries {
		if entry.tag != "" && entry.detour != "" {
			_, _ = resolveTag(entry.tag, map[string]bool{})
		}
	}

	ensureRouteForOutboundTag := func(rawTag string) (string, bool) {
		rID, _, ok := ensureRouteForTag(rawTag, map[string]bool{})
		return rID, ok
	}

	// Resolve route.final: if explicitly specified, it MUST resolve cleanly; only
	// when route.final is omitted do we use sing-box's implicit first outbound.
	finalRouteID := ""
	if doc.Route != nil && strings.TrimSpace(doc.Route.Final) != "" {
		explicitFinal := strings.TrimSpace(doc.Route.Final)
		rID, ok := ensureRouteForOutboundTag(explicitFinal)
		if !ok {
			return policySyncResult{}, fmt.Errorf("policy default outbound %q could not be resolved", explicitFinal)
		}
		finalRouteID = rID
	} else {
		if firstDeclaredOutboundTag != "" {
			if rID, ok := ensureRouteForOutboundTag(firstDeclaredOutboundTag); ok {
				finalRouteID = rID
			} else {
				return policySyncResult{}, fmt.Errorf("implicit policy default outbound %q could not be resolved", firstDeclaredOutboundTag)
			}
		}
		if finalRouteID == "" {
			for _, r := range syncedRoutes {
				if r.Kind == "single" || r.Kind == "wireguard" {
					finalRouteID = r.ID
					break
				}
			}
		}
		if finalRouteID == "" && len(mergedNodes) > 0 {
			allIDs := make([]string, 0, len(mergedNodes))
			for _, n := range mergedNodes {
				if n.Enabled && !n.PinnedStale && !unusableDetourNodeIDs[n.ID] {
					allIDs = append(allIDs, n.ID)
				}
			}
			if len(allIDs) > 0 {
				routeID := policyObjectID(configured.ID, "rt", "proxy", usedIDs)
				r := model.Route{
					ID:                 routeID,
					Enabled:            true,
					Name:               firstNonEmptyText(configured.Name, "Proxy"),
					Kind:               "single",
					SourceSubscription: configured.ID,
				}
				if len(allIDs) == 1 {
					r.Node = allIDs[0]
				} else {
					r.Nodes = allIDs
				}
				syncedRoutes = append(syncedRoutes, r)
				routeKindByID[routeID] = "single"
				finalRouteID = routeID
			}
		}
		if finalRouteID == "" {
			finalRouteID = directRouteID
		}
	}

	// 4. Parse route.rule_set (both local geosite/geoip aliases and remote URL rule-sets).
	httpClientDetourByTag := make(map[string]string, len(doc.HTTPClients))
	httpClientDefined := make(map[string]bool, len(doc.HTTPClients))
	for _, hc := range doc.HTTPClients {
		tag := strings.TrimSpace(hc.Tag)
		if tag != "" {
			httpClientDefined[tag] = true
			httpClientDetourByTag[tag] = strings.TrimSpace(hc.Detour)
		}
	}
	resolveHTTPClientDetour := func(raw json.RawMessage, defaultClientTag string) (string, bool) {
		trimmedHC := strings.TrimSpace(string(raw))
		if trimmedHC == "" || trimmedHC == "null" {
			defTag := strings.TrimSpace(defaultClientTag)
			if defTag == "" {
				return "", true
			}
			if !httpClientDefined[defTag] {
				return "", false
			}
			return httpClientDetourByTag[defTag], true
		}
		if strings.HasPrefix(trimmedHC, `"`) {
			var clientTag string
			if err := json.Unmarshal(raw, &clientTag); err != nil {
				return "", false
			}
			clientTag = strings.TrimSpace(clientTag)
			if clientTag == "" {
				return "", true
			}
			if !httpClientDefined[clientTag] {
				return "", false
			}
			return httpClientDetourByTag[clientTag], true
		}
		var hcObj struct {
			Tag    string `json:"tag"`
			Detour string `json:"detour"`
		}
		if err := json.Unmarshal(raw, &hcObj); err != nil {
			return "", false
		}
		if detour := strings.TrimSpace(hcObj.Detour); detour != "" {
			return detour, true
		}
		if clientTag := strings.TrimSpace(hcObj.Tag); clientTag != "" {
			if !httpClientDefined[clientTag] {
				return "", false
			}
			return httpClientDetourByTag[clientTag], true
		}
		return "", true
	}

	var syncedRuleSets []model.RuleSet
	remoteRuleSetIDByTag := map[string]string{}
	localGeoByTag := map[string]string{} // tag -> "geosite:<cat>" or "geoip:<cat>"
	rejectedRuleSetTags := map[string]bool{}
	markEntryTagsRejected := func(tags []string) {
		for _, rawTag := range tags {
			if t := strings.TrimSpace(rawTag); t != "" {
				rejectedRuleSetTags[t] = true
			}
		}
	}
	if doc.Route != nil {
		for _, entry := range doc.Route.RuleSet {
			rsType := strings.ToLower(strings.TrimSpace(entry.Type))
			switch rsType {
			case "local", "":
				for _, tag := range entry.Tag {
					tag = strings.TrimSpace(tag)
					if tag == "" {
						continue
					}
					if geoExpr := detectLocalGeoExpression(tag, entry.Path); geoExpr != "" {
						localGeoByTag[tag] = geoExpr
					} else {
						rejectedRuleSetTags[tag] = true
						recordPolicySkip("ruleset", "UNSUPPORTED_PARAMETER", "Skipped non-Geo local rule-set file reference")
					}
				}
			case "remote":
				detourTag := strings.TrimSpace(entry.DownloadDetour)
				if detourTag == "" {
					resolvedDetour, hcOK := resolveHTTPClientDetour(entry.HTTPClient, doc.Route.DefaultHTTPClient)
					if !hcOK {
						markEntryTagsRejected(entry.Tag)
						recordPolicySkip("ruleset", "UNSUPPORTED_PARAMETER", "Skipped remote rule-set with unresolved http_client reference")
						continue
					}
					detourTag = resolvedDetour
				}
				detourRouteID := ""
				if detourTag != "" {
					rID, ok := ensureRouteForOutboundTag(detourTag)
					if !ok || rID == "" || rID == blockRouteID {
						markEntryTagsRejected(entry.Tag)
						recordPolicySkip("ruleset", "UNSUPPORTED_PARAMETER", "Skipped remote rule-set with unresolvable or unsupported download detour")
						continue
					}
					if rID != directRouteID {
						detourRouteID = rID
					}
				}
				interval := normalizeSteerDuration(entry.UpdateInterval)
				for _, rawTag := range entry.Tag {
					tag := strings.TrimSpace(rawTag)
					if tag == "" {
						continue
					}
					expandedURL := strings.ReplaceAll(strings.TrimSpace(entry.URL), "{tag}", tag)
					if geoExpr := detectSteerHostedGeoURL(tag, expandedURL); geoExpr != "" {
						localGeoByTag[tag] = geoExpr
						continue
					}
					parsedURL, urlErr := url.Parse(expandedURL)
					if urlErr != nil || (!strings.EqualFold(parsedURL.Scheme, "http") && !strings.EqualFold(parsedURL.Scheme, "https")) || parsedURL.Host == "" || parsedURL.Fragment != "" {
						rejectedRuleSetTags[tag] = true
						recordPolicySkip("ruleset", "INVALID_URI", "Invalid remote rule-set URL")
						continue
					}
					format := strings.ToLower(strings.TrimSpace(entry.Format))
					if format == "" {
						if strings.HasSuffix(strings.ToLower(parsedURL.Path), ".json") {
							format = "source"
						} else {
							format = "binary"
						}
					}
					if format != "binary" && format != "source" {
						rejectedRuleSetTags[tag] = true
						recordPolicySkip("ruleset", "UNSUPPORTED_PARAMETER", "Unsupported remote rule-set format")
						continue
					}
					rsID := policyObjectID(configured.ID, "rs", tag, usedIDs)
					syncedRuleSets = append(syncedRuleSets, model.RuleSet{
						ID:                 rsID,
						Enabled:            true,
						Name:               tag,
						Format:             format,
						URL:                expandedURL,
						Detour:             detourRouteID,
						UpdateInterval:     interval,
						SourceSubscription: configured.ID,
					})
					remoteRuleSetIDByTag[tag] = rsID
				}
			default:
				markEntryTagsRejected(entry.Tag)
				recordPolicySkip("ruleset", "UNSUPPORTED_PARAMETER", "Skipped unsupported rule-set type")
			}
		}
	}

	// 5. Parse dns.servers & dns.rules -> DNSProfiles and per-rule DNS matcher.
	var syncedDNSProfiles []model.DNSProfile
	dnsProfileByServerTag := map[string]string{}
	directDNSProfileID := ""

	if doc.DNS != nil {
		for _, srv := range doc.DNS.Servers {
			profile, detourTag, ok := convertSingBoxDNSServer(srv, configured.ID, usedIDs)
			if !ok {
				continue
			}
			if !opts.FollowBusinessDNS {
				profile.QueryRoute = directRouteID
			}
			if detourTag != "" {
				routeID, exists := ensureRouteForOutboundTag(detourTag)
				if !exists || routeID == "" || routeID == blockRouteID {
					recordPolicySkip("dns", "UNSUPPORTED_PARAMETER", "Skipped DNS server with unavailable query detour")
					continue
				}
				profile.QueryRoute = routeID
			}
			syncedDNSProfiles = append(syncedDNSProfiles, profile)
			if srv.Tag != "" {
				dnsProfileByServerTag[strings.TrimSpace(srv.Tag)] = profile.ID
			}
			if profile.QueryRoute == "" || profile.QueryRoute == directRouteID {
				if directDNSProfileID == "" {
					directDNSProfileID = profile.ID
				}
			}
		}
	}

	existingEnabledDNS := firstEnabledDNSProfileID(stripped.DNSProfiles)
	finalDNSProfileID := ""
	if doc.DNS != nil && strings.TrimSpace(doc.DNS.Final) != "" {
		finalDNSProfileID = dnsProfileByServerTag[strings.TrimSpace(doc.DNS.Final)]
	}
	if finalDNSProfileID == "" && len(syncedDNSProfiles) > 0 {
		finalDNSProfileID = syncedDNSProfiles[0].ID
	}
	if finalDNSProfileID == "" {
		finalDNSProfileID = existingEnabledDNS
	}
	if directDNSProfileID == "" {
		directDNSProfileID = existingEnabledDNS
		if directDNSProfileID == "" {
			directDNSProfileID = finalDNSProfileID
		}
	}

	dnsHints := buildPolicyDNSHints(doc.DNS, dnsProfileByServerTag, remoteRuleSetIDByTag, localGeoByTag, rejectedRuleSetTags)
	chooseFallbackDNSProfile := func() string {
		if finalDNSProfileID != "" {
			return finalDNSProfileID
		}
		if directDNSProfileID != "" {
			return directDNSProfileID
		}
		return existingEnabledDNS
	}

	synthesizedGeoDetourID := ""
	if finalRouteID != "" && finalRouteID != directRouteID && finalRouteID != blockRouteID {
		synthesizedGeoDetourID = finalRouteID
	}
	synthesizedGeoRuleSetByExpr := map[string]string{}
	ensureSynthesizedGeoRuleSet := func(geoExpr string) (string, bool) {
		if existingID, ok := synthesizedGeoRuleSetByExpr[geoExpr]; ok {
			return existingID, true
		}
		geoKind, geoCat, ok := strings.Cut(geoExpr, ":")
		if !ok || (geoKind != "geosite" && geoKind != "geoip") || !model.ValidGeoCategory(geoCat) {
			return "", false
		}
		rsID := policyObjectID(configured.ID, "rs", geoExpr, usedIDs)
		syncedRuleSets = append(syncedRuleSets, model.RuleSet{
			ID:                 rsID,
			Enabled:            true,
			Name:               geoExpr,
			Format:             "binary",
			URL:                sources.GeoRules + "/steer-" + geoKind + "-" + geoCat + ".srs",
			Detour:             synthesizedGeoDetourID,
			UpdateInterval:     "24h",
			SourceSubscription: configured.ID,
		})
		dnsHints.registerSynthesizedGeo(geoExpr, rsID)
		synthesizedGeoRuleSetByExpr[geoExpr] = rsID
		return rsID, true
	}

	// 6. Parse route.rules -> ordered policy Rules, partitioning heterogeneous
	// rule_set alternatives and per-domain DNS hints before coalescing adjacent
	// single-dimension rules sharing identical (route, dns_profile).
	var rawDraftRules []draftPolicyRule
	var emitPartitionedDraftRule func(cand draftPolicyRule)
	emitPartitionedDraftRule = func(cand draftPolicyRule) {
		total := len(cand.ruleSet) + len(cand.domainMatch) + len(cand.ipMatch) +
			len(cand.sourceIPCIDR) + len(cand.network) + len(cand.protocol) + len(cand.port) + len(cand.portRange)
		if total == 0 {
			return
		}
		// In sing-box, destination domain conditions and destination IP conditions
		// belong to the same OR group (ruleMatchDestinationAddress), whereas Steer
		// combines DomainMatch and IPMatch with AND. Split rules carrying both into
		// adjacent rules preserving all shared constraints.
		if len(cand.domainMatch) > 0 && len(cand.ipMatch) > 0 {
			domCand := cand
			domCand.ipMatch = nil
			emitPartitionedDraftRule(domCand)

			ipCand := cand
			ipCand.domainMatch = nil
			emitPartitionedDraftRule(ipCand)
			return
		}
		fallbackDNS := chooseFallbackDNSProfile()
		if len(cand.domainMatch) > 0 && len(cand.ruleSet) == 0 {
			var order []string
			byDNS := map[string][]string{}
			for _, expr := range cand.domainMatch {
				dnsID := firstNonEmptyText(dnsHints.matchSingleDomain(expr), fallbackDNS)
				if dnsID == "" {
					continue
				}
				if _, seen := byDNS[dnsID]; !seen {
					order = append(order, dnsID)
				}
				byDNS[dnsID] = append(byDNS[dnsID], expr)
			}
			for _, dnsID := range order {
				part := cand
				part.dnsProfileID = dnsID
				part.domainMatch = byDNS[dnsID]
				rawDraftRules = append(rawDraftRules, part)
			}
			return
		}
		if len(cand.ruleSet) > 0 && len(cand.domainMatch) == 0 {
			var order []string
			byDNS := map[string][]string{}
			for _, rsID := range cand.ruleSet {
				dnsID := firstNonEmptyText(dnsHints.matchSingleRuleSet(rsID), fallbackDNS)
				if dnsID == "" {
					continue
				}
				if _, seen := byDNS[dnsID]; !seen {
					order = append(order, dnsID)
				}
				byDNS[dnsID] = append(byDNS[dnsID], rsID)
			}
			for _, dnsID := range order {
				part := cand
				part.dnsProfileID = dnsID
				part.ruleSet = byDNS[dnsID]
				rawDraftRules = append(rawDraftRules, part)
			}
			return
		}
		if len(cand.domainMatch) > 0 && len(cand.ruleSet) > 0 {
			uniformDNS := func(items []string, lookup func(string) string) string {
				resolved := ""
				for _, item := range items {
					h := lookup(item)
					if h == "" {
						return ""
					}
					if resolved == "" {
						resolved = h
					} else if resolved != h {
						return ""
					}
				}
				return resolved
			}
			dnsID := uniformDNS(cand.domainMatch, dnsHints.matchSingleDomain)
			if dnsID == "" {
				dnsID = uniformDNS(cand.ruleSet, dnsHints.matchSingleRuleSet)
			}
			if dnsID == "" {
				dnsID = fallbackDNS
			}
			if dnsID == "" {
				return
			}
			cand.dnsProfileID = dnsID
			rawDraftRules = append(rawDraftRules, cand)
			return
		}
		if fallbackDNS == "" {
			return
		}
		cand.dnsProfileID = fallbackDNS
		rawDraftRules = append(rawDraftRules, cand)
	}
	routeNameByID := map[string]string{}
	for _, r := range stripped.Routes {
		routeNameByID[r.ID] = firstNonEmptyText(r.Name, r.ID)
	}
	for _, r := range syncedRoutes {
		routeNameByID[r.ID] = firstNonEmptyText(r.Name, r.ID)
	}

	missingRuleTarget := false
	var lowerRouteRule func(rr singBoxRouteRule)
	lowerRouteRule = func(rr singBoxRouteRule) {
		action := strings.ToLower(strings.TrimSpace(rr.Action))
		switch action {
		case "sniff", "hijack-dns", "resolve", "route-options":
			return
		}
		if rr.Invert || strings.TrimSpace(rr.ClashMode) != "" || rr.UnsupportedMatch {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with unsupported match condition")
			return
		}
		if strings.EqualFold(rr.Type, "logical") {
			if strings.EqualFold(rr.Mode, "or") {
				for _, child := range rr.Rules {
					if child.Action == "" {
						child.Action = rr.Action
					}
					if child.Outbound == "" {
						child.Outbound = rr.Outbound
					}
					lowerRouteRule(child)
				}
			} else {
				recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped non-OR logical policy rule")
			}
			return
		}

		targetRouteID := ""
		if action == "reject" {
			targetRouteID = blockRouteID
		} else if ob := strings.TrimSpace(rr.Outbound); ob != "" {
			rID, ok := ensureRouteForOutboundTag(ob)
			if !ok {
				missingRuleTarget = true
				return
			}
			targetRouteID = rID
		} else {
			return
		}

		var dRule draftPolicyRule
		dRule.routeID = targetRouteID
		dRule.routeLabel = routeNameByID[targetRouteID]

		hasInputDomain := len(rr.Domain)+len(rr.DomainSuffix)+len(rr.DomainKeyword)+len(rr.DomainRegex) > 0
		for _, d := range rr.Domain {
			d = strings.TrimSpace(d)
			if isValidPolicyDomain(d) {
				dRule.domainMatch = appendUniqueString(dRule.domainMatch, "full:"+d)
			}
		}
		for _, ds := range rr.DomainSuffix {
			rawDS := strings.TrimSpace(ds)
			if strings.HasPrefix(rawDS, ".") {
				bare := strings.TrimPrefix(rawDS, ".")
				if isValidPolicyDomain(bare) {
					dRule.domainMatch = appendUniqueString(dRule.domainMatch, `regexp:(?i)^.+\.`+regexp.QuoteMeta(bare)+`$`)
				}
			} else if isValidPolicyDomain(rawDS) {
				dRule.domainMatch = appendUniqueString(dRule.domainMatch, "domain:"+rawDS)
			}
		}
		for _, kw := range rr.DomainKeyword {
			kw = strings.TrimSpace(kw)
			if kw != "" && !strings.ContainsAny(kw, ":\r\n\t ") {
				dRule.domainMatch = appendUniqueString(dRule.domainMatch, kw)
			}
		}
		for _, re := range rr.DomainRegex {
			re = strings.TrimSpace(re)
			if re != "" && !strings.ContainsAny(re, "\r\n\t ") {
				if _, err := regexp.Compile(re); err == nil {
					dRule.domainMatch = appendUniqueString(dRule.domainMatch, "regexp:"+re)
				}
			}
		}
		if hasInputDomain && len(dRule.domainMatch) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with invalid domain match clause")
			return
		}

		hasInputIP := rr.IPIsPrivate || len(rr.IPCIDR) > 0
		if rr.IPIsPrivate {
			// Exact complement of sing/common/network.IsPublicAddr(addr):
			// private (RFC 1918 / RFC 4193), loopback, link-local unicast,
			// multicast (including interface-local), and unspecified.
			for _, cidr := range []string{
				"0.0.0.0/32", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16",
				"172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4",
				"::/128", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8",
			} {
				dRule.ipMatch = appendUniqueString(dRule.ipMatch, cidr)
			}
		}
		for _, rawIP := range rr.IPCIDR {
			if norm := normalizeIPOrCIDR(rawIP, false); norm != "" {
				dRule.ipMatch = appendUniqueString(dRule.ipMatch, norm)
			}
		}
		if hasInputIP && len(dRule.ipMatch) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with invalid IP match clause")
			return
		}

		for _, rawSrc := range rr.SourceIPCIDR {
			if norm := normalizeIPOrCIDR(rawSrc, true); norm != "" {
				dRule.sourceIPCIDR = appendUniqueString(dRule.sourceIPCIDR, norm)
			}
		}
		if len(rr.SourceIPCIDR) > 0 && len(dRule.sourceIPCIDR) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with invalid source IP match clause")
			return
		}

		for _, netName := range rr.Network {
			n := strings.ToLower(strings.TrimSpace(netName))
			if n == "tcp" || n == "udp" {
				dRule.network = appendUniqueString(dRule.network, n)
			}
		}
		if len(rr.Network) > 0 && len(dRule.network) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with unsupported network clause")
			return
		}

		for _, proto := range rr.Protocol {
			p := strings.ToLower(strings.TrimSpace(proto))
			switch p {
			case "tls", "http", "quic", "dns", "stun", "bittorrent", "dtls", "ssh", "rdp", "ntp":
				dRule.protocol = appendUniqueString(dRule.protocol, p)
			}
		}
		if len(rr.Protocol) > 0 && len(dRule.protocol) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with unsupported protocol clause")
			return
		}

		hasInputPort := len(rr.Port)+len(rr.PortRange) > 0
		for _, port := range rr.Port {
			if port >= 1 && port <= 65535 && !slices.Contains(dRule.port, port) {
				dRule.port = append(dRule.port, port)
			}
		}
		for _, pr := range rr.PortRange {
			norm := normalizeStrictPortRange(pr)
			if norm != "" {
				dRule.portRange = appendUniqueString(dRule.portRange, norm)
			}
		}
		if hasInputPort && len(dRule.port)+len(dRule.portRange) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with invalid port clause")
			return
		}

		var rsOpaqueRemoteIDs, rsSynthGeoIDs, rsGeoSites, rsGeoIPs []string
		for _, rsTag := range rr.RuleSet {
			rsTag = strings.TrimSpace(rsTag)
			if rejectedRuleSetTags[rsTag] {
				continue
			}
			if rsID, ok := remoteRuleSetIDByTag[rsTag]; ok {
				rsOpaqueRemoteIDs = appendUniqueString(rsOpaqueRemoteIDs, rsID)
				continue
			}
			geoExpr := localGeoByTag[rsTag]
			if geoExpr == "" {
				geoExpr = detectLocalGeoExpression(rsTag, "")
			}
			if strings.HasPrefix(geoExpr, "geosite:") {
				if opts.AvailableGeo != nil && !opts.AvailableGeo[geoExpr] {
					if rsID, ok := ensureSynthesizedGeoRuleSet(geoExpr); ok {
						rsSynthGeoIDs = appendUniqueString(rsSynthGeoIDs, rsID)
					} else {
						recordPolicySkip("geosite", "UNSUPPORTED_PARAMETER", "GeoSite category is not present in installed geodata")
					}
					continue
				}
				rsGeoSites = appendUniqueString(rsGeoSites, geoExpr)
			} else if strings.HasPrefix(geoExpr, "geoip:") {
				if opts.AvailableGeo != nil && !opts.AvailableGeo[geoExpr] {
					if rsID, ok := ensureSynthesizedGeoRuleSet(geoExpr); ok {
						rsSynthGeoIDs = appendUniqueString(rsSynthGeoIDs, rsID)
					} else {
						recordPolicySkip("geoip", "UNSUPPORTED_PARAMETER", "GeoIP category is not present in installed geodata")
					}
					continue
				}
				rsGeoIPs = appendUniqueString(rsGeoIPs, geoExpr)
			}
		}
		if len(rr.RuleSet) > 0 && len(rsOpaqueRemoteIDs)+len(rsSynthGeoIDs)+len(rsGeoSites)+len(rsGeoIPs) == 0 {
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule with unresolved rule_set clause")
			return
		}
		if len(rsOpaqueRemoteIDs) > 0 && (hasInputDomain || hasInputIP || len(rr.SourceIPCIDR) > 0 || hasInputPort) {
			// sing-box merges a single-rule remote rule-set's address/port groups
			// with outer address/port groups (RuleSetItem.matchWithOuterGroups),
			// whereas Steer combines RuleSet with outer fields via logical AND.
			// Refuse silent semantic drift when an opaque remote rule-set is paired
			// with outer address or port group conditions.
			recordPolicySkip("rule", "UNSUPPORTED_PARAMETER", "Skipped policy rule combining remote rule_set with outer address or port conditions")
			return
		}

		allDomains := append(append([]string(nil), dRule.domainMatch...), rsGeoSites...)
		allIPs := append(append([]string(nil), dRule.ipMatch...), rsGeoIPs...)
		allRuleSets := append(append([]string(nil), rsOpaqueRemoteIDs...), rsSynthGeoIDs...)

		baseRule := dRule
		baseRule.domainMatch = nil
		baseRule.ipMatch = nil
		baseRule.ruleSet = nil

		nonEmptyDestAlternatives := 0
		if len(allRuleSets) > 0 {
			nonEmptyDestAlternatives++
		}
		if len(allDomains) > 0 {
			nonEmptyDestAlternatives++
		}
		if len(allIPs) > 0 {
			nonEmptyDestAlternatives++
		}
		if nonEmptyDestAlternatives == 0 {
			emitPartitionedDraftRule(baseRule)
			return
		}
		// All destination-address alternatives (domains, IPs, GeoSite/GeoIP, and
		// OR-listed rule_set entries) belong to the same OR group while preserving
		// shared non-destination constraints (source_ip_cidr, network, protocol, port).
		if len(allRuleSets) > 0 {
			alt := baseRule
			alt.ruleSet = allRuleSets
			emitPartitionedDraftRule(alt)
		}
		if len(allDomains) > 0 {
			alt := baseRule
			alt.domainMatch = allDomains
			emitPartitionedDraftRule(alt)
		}
		if len(allIPs) > 0 {
			alt := baseRule
			alt.ipMatch = allIPs
			emitPartitionedDraftRule(alt)
		}
	}

	if doc.Route != nil {
		for _, rr := range doc.Route.Rules {
			lowerRouteRule(rr)
		}
	}

	if opts.ExclusivePolicy && missingRuleTarget {
		return policySyncResult{}, fmt.Errorf("policy needs unavailable subscription nodes or routes")
	}

	// Coalesce immediately-adjacent pure domain_match or pure ip_match rules
	// that share identical (routeID, dnsProfileID).
	isPureDomain := func(r draftPolicyRule) bool {
		return len(r.domainMatch) > 0 && len(r.ipMatch) == 0 && len(r.ruleSet) == 0 &&
			len(r.sourceIPCIDR) == 0 && len(r.network) == 0 && len(r.protocol) == 0 &&
			len(r.port) == 0 && len(r.portRange) == 0
	}
	isPureIP := func(r draftPolicyRule) bool {
		return len(r.ipMatch) > 0 && len(r.domainMatch) == 0 && len(r.ruleSet) == 0 &&
			len(r.sourceIPCIDR) == 0 && len(r.network) == 0 && len(r.protocol) == 0 &&
			len(r.port) == 0 && len(r.portRange) == 0
	}

	var coalesced []draftPolicyRule
	for _, item := range rawDraftRules {
		if len(coalesced) > 0 {
			prev := &coalesced[len(coalesced)-1]
			if prev.routeID == item.routeID && prev.dnsProfileID == item.dnsProfileID {
				if isPureDomain(*prev) && isPureDomain(item) {
					for _, expr := range item.domainMatch {
						prev.domainMatch = appendUniqueString(prev.domainMatch, expr)
					}
					continue
				}
				if isPureIP(*prev) && isPureIP(item) {
					for _, expr := range item.ipMatch {
						prev.ipMatch = appendUniqueString(prev.ipMatch, expr)
					}
					continue
				}
			}
		}
		coalesced = append(coalesced, item)
	}

	ruleSetNameByID := make(map[string]string, len(syncedRuleSets))
	for _, rs := range syncedRuleSets {
		ruleSetNameByID[rs.ID] = firstNonEmptyText(rs.Name, rs.ID)
	}

	syncedRules := make([]model.Rule, 0, len(coalesced))
	for idx, item := range coalesced {
		summaryKey := summarizeDraftPolicyRule(item, ruleSetNameByID)
		idSeed := fmt.Sprintf("%d:%s:%s:%s", idx, item.routeID, item.dnsProfileID, summaryKey)
		ruleID := policyObjectID(configured.ID, "rl", idSeed, usedIDs)
		syncedRules = append(syncedRules, model.Rule{
			ID:                 ruleID,
			Enabled:            true,
			Name:               summaryKey,
			DNSProfile:         item.dnsProfileID,
			Route:              item.routeID,
			RuleSet:            item.ruleSet,
			DomainMatch:        item.domainMatch,
			IPMatch:            item.ipMatch,
			SourceIPCIDR:       item.sourceIPCIDR,
			Network:            item.network,
			Protocol:           item.protocol,
			Port:               item.port,
			PortRange:          item.portRange,
			SourceSubscription: configured.ID,
		})
	}

	// Assemble candidate Intent: manual objects first, policy-synced objects
	// ordered deterministically by candidate.Subscriptions order, and Default
	// rule owned by the primary (first enabled) policy subscription.
	candidate := stripped
	if configured.AppliesNodes() {
		candidate.Nodes = Replace(stripped.Nodes, configured.ID, mergedNodes)
	}
	candidate.WireGuardTunnels = append(append([]model.WireGuardTunnel(nil), stripped.WireGuardTunnels...), syncedWGTunnels...)
	candidate.RuleSets = append(append([]model.RuleSet(nil), stripped.RuleSets...), syncedRuleSets...)
	candidate.Routes = append(append([]model.Route(nil), stripped.Routes...), syncedRoutes...)
	candidate.DNSProfiles = append(append([]model.DNSProfile(nil), stripped.DNSProfiles...), syncedDNSProfiles...)

	primaryPolicySubID := ""
	for _, sub := range candidate.Subscriptions {
		if sub.Enabled && sub.AppliesRules() {
			primaryPolicySubID = sub.ID
			break
		}
	}

	var manualRules, tailRules []model.Rule
	rulesByPolicySub := map[string][]model.Rule{
		configured.ID: syncedRules,
	}
	var unownedOtherPolicyRules []model.Rule
	knownSubIDs := make(map[string]bool, len(candidate.Subscriptions))
	for _, sub := range candidate.Subscriptions {
		knownSubIDs[sub.ID] = true
	}
	for _, r := range stripped.Rules {
		if r.Default {
			if primaryPolicySubID == "" || primaryPolicySubID == configured.ID {
				if finalRouteID != "" {
					r.Route = finalRouteID
				}
				if finalDNSProfileID != "" {
					r.DNSProfile = finalDNSProfileID
				}
				r.SourceSubscription = configured.ID
			}
			tailRules = append(tailRules, r)
			continue
		}
		if r.SourceSubscription == "" {
			manualRules = append(manualRules, r)
		} else if knownSubIDs[r.SourceSubscription] {
			rulesByPolicySub[r.SourceSubscription] = append(rulesByPolicySub[r.SourceSubscription], r)
		} else {
			unownedOtherPolicyRules = append(unownedOtherPolicyRules, r)
		}
	}

	combinedRules := make([]model.Rule, 0, len(stripped.Rules)+len(syncedRules))
	combinedRules = append(combinedRules, manualRules...)
	for _, sub := range candidate.Subscriptions {
		if subRules := rulesByPolicySub[sub.ID]; len(subRules) > 0 {
			combinedRules = append(combinedRules, subRules...)
		}
	}
	combinedRules = append(combinedRules, unownedOtherPolicyRules...)
	combinedRules = append(combinedRules, tailRules...)
	candidate.Rules = combinedRules
	if opts.AllowDNSHosts {
		hosts, err := policyDNSHosts(doc.DNS, recordPolicySkip)
		if err != nil {
			return policySyncResult{}, err
		}
		candidate.Subscriptions = slices.Clone(candidate.Subscriptions)
		for i, sub := range candidate.Subscriptions {
			if sub.ID == configured.ID {
				candidate.Subscriptions[i].DNSHosts = hosts
				break
			}
		}
	}

	return policySyncResult{
		Candidate:   candidate,
		MergedNodes: mergedNodes,
		ParseResult: parsed,
	}, nil
}

func removeSubscriptionPolicyObjects(base model.Intent, subscriptionID string) model.Intent {
	out := base
	if len(base.WireGuardTunnels) > 0 {
		wgs := make([]model.WireGuardTunnel, 0, len(base.WireGuardTunnels))
		for _, item := range base.WireGuardTunnels {
			if item.SourceSubscription != subscriptionID {
				wgs = append(wgs, item)
			}
		}
		out.WireGuardTunnels = wgs
	}
	if len(base.RuleSets) > 0 {
		sets := make([]model.RuleSet, 0, len(base.RuleSets))
		for _, item := range base.RuleSets {
			if item.SourceSubscription != subscriptionID {
				sets = append(sets, item)
			}
		}
		out.RuleSets = sets
	}
	routes := make([]model.Route, 0, len(base.Routes))
	for _, item := range base.Routes {
		if item.SourceSubscription != subscriptionID || item.Kind == "direct" {
			routes = append(routes, item)
		}
	}
	out.Routes = routes

	dnsProfiles := make([]model.DNSProfile, 0, len(base.DNSProfiles))
	for _, item := range base.DNSProfiles {
		if item.SourceSubscription != subscriptionID {
			dnsProfiles = append(dnsProfiles, item)
		}
	}
	out.DNSProfiles = dnsProfiles

	rules := make([]model.Rule, 0, len(base.Rules))
	for _, item := range base.Rules {
		if item.Default || item.SourceSubscription != subscriptionID {
			rules = append(rules, item)
		}
	}
	out.Rules = rules
	return out
}

// A subscription can configure its endpoint but cannot grant access to local
// services. Only carry over local grants for the same tunnel and peer identities.
func retainedWireGuardAccess(old, next model.WireGuardTunnel) []model.WireGuardAccess {
	if !old.Enabled || !next.Enabled || old.SourceSubscription == "" || old.SourceSubscription != next.SourceSubscription ||
		old.ID != next.ID || old.Name != next.Name || old.PrivateKey == "" || old.PrivateKey != next.PrivateKey ||
		len(old.Peers) != len(next.Peers) || len(old.Address) == 0 {
		return nil
	}
	before, after := slices.Clone(old.Address), slices.Clone(next.Address)
	slices.Sort(before)
	slices.Sort(after)
	if !slices.Equal(before, after) {
		return nil
	}

	// Intersect per peer, then union. Merely checking that an IP is still
	// allowed by *some* peer would transfer grants when prefixes move.
	previous, current := wireGuardSourceOwners(old.Peers), wireGuardSourceOwners(next.Peers)
	if previous == nil || current == nil {
		return nil
	}
	var stable netipx.IPSetBuilder
	for key, prior := range previous {
		now, ok := current[key]
		if !ok || prior.psk != now.psk {
			return nil
		}
		oldSet, err := prior.sources.IPSet()
		if err != nil {
			return nil
		}
		now.sources.Intersect(oldSet)
		common, err := now.sources.IPSet()
		if err != nil {
			return nil
		}
		stable.AddSet(common)
	}
	trusted, err := stable.IPSet()
	if err != nil {
		return nil
	}
	var retained []model.WireGuardAccess
	for _, grant := range old.Access {
		if len(grant.SourceIPCIDR) == 0 || slices.ContainsFunc(grant.SourceIPCIDR, func(raw string) bool {
			source, err := netip.ParsePrefix(raw)
			return err != nil || source.Addr().Is4In6() || !trusted.ContainsPrefix(source.Masked())
		}) {
			continue
		}
		grant.SourceIPCIDR = slices.Clone(grant.SourceIPCIDR)
		retained = append(retained, grant)
	}
	return retained
}

type wireGuardSourceOwner struct {
	psk     string
	sources netipx.IPSetBuilder
}

// Apply broad prefixes before narrower ones, as WireGuard authenticates
// source addresses against the peer with the longest matching AllowedIP.
func wireGuardSourceOwners(peers []model.WireGuardPeer) map[string]*wireGuardSourceOwner {
	if len(peers) == 0 || len(peers) > 32 {
		return nil
	}
	owners := make(map[string]*wireGuardSourceOwner, len(peers))
	routes := make(map[netip.Prefix]string)
	var prefixes []netip.Prefix
	for _, peer := range peers {
		if peer.PublicKey == "" || owners[peer.PublicKey] != nil {
			return nil
		}
		owners[peer.PublicKey] = &wireGuardSourceOwner{psk: peer.PreSharedKey}
		for _, raw := range peer.AllowedIPs {
			p, err := netip.ParsePrefix(raw)
			if err != nil || p.Addr().Is4In6() {
				return nil
			}
			p = p.Masked()
			if key, seen := routes[p]; seen && key != peer.PublicKey {
				return nil
			}
			routes[p] = peer.PublicKey
			prefixes = append(prefixes, p)
		}
	}
	slices.SortFunc(prefixes, func(a, b netip.Prefix) int { return a.Bits() - b.Bits() })
	for _, prefix := range prefixes {
		for key, owner := range owners {
			if key == routes[prefix] {
				owner.sources.AddPrefix(prefix)
			} else {
				owner.sources.RemovePrefix(prefix)
			}
		}
	}
	return owners
}

func convertSingBoxWireGuard(
	ep singBoxWireGuardEndpoint,
	subscriptionID, tag string,
	usedIDs map[string]bool,
) (model.WireGuardTunnel, error) {
	var addresses []string
	for _, rawAddr := range ep.Address {
		rawAddr = strings.TrimSpace(rawAddr)
		if p, err := netip.ParsePrefix(rawAddr); err == nil {
			hostPrefix := netip.PrefixFrom(p.Addr(), p.Addr().BitLen()).String()
			addresses = appendUniqueString(addresses, hostPrefix)
		} else if addr, addrErr := netip.ParseAddr(rawAddr); addrErr == nil {
			hostPrefix := netip.PrefixFrom(addr, addr.BitLen()).String()
			addresses = appendUniqueString(addresses, hostPrefix)
		}
	}
	if len(addresses) == 0 {
		return model.WireGuardTunnel{}, fmt.Errorf("WireGuard endpoint missing valid address")
	}

	rawPeers := ep.Peers
	if len(rawPeers) == 0 && ep.PeerPublicKey != "" {
		rawPeers = []singBoxWireGuardPeer{{
			Server:       ep.Server,
			ServerPort:   ep.ServerPort,
			PublicKey:    ep.PeerPublicKey,
			PreSharedKey: ep.PreSharedKey,
			AllowedIPs:   stringOrSlice{"0.0.0.0/0", "::/0"},
		}}
	}
	if len(rawPeers) == 0 {
		return model.WireGuardTunnel{}, fmt.Errorf("WireGuard endpoint missing peers")
	}

	peers := make([]model.WireGuardPeer, 0, len(rawPeers))
	for _, rp := range rawPeers {
		server := firstNonEmptyText(rp.Address, rp.Server)
		port := rp.Port
		if port == 0 {
			port = rp.ServerPort
		}
		var allowed []string
		for _, cidr := range rp.AllowedIPs {
			norm := normalizeIPOrCIDR(cidr, true)
			if norm == "" {
				return model.WireGuardTunnel{}, fmt.Errorf("WireGuard peer contains invalid allowed_ips prefix %q", cidr)
			}
			allowed = appendUniqueString(allowed, norm)
		}
		if len(allowed) == 0 {
			return model.WireGuardTunnel{}, fmt.Errorf("WireGuard peer missing allowed_ips")
		}
		keepalive := parseKeepaliveSeconds(rp.PersistentKeepaliveInterval)
		peers = append(peers, model.WireGuardPeer{
			PublicKey:           strings.TrimSpace(rp.PublicKey),
			PreSharedKey:        strings.TrimSpace(rp.PreSharedKey),
			Server:              server,
			ServerPort:          port,
			AllowedIPs:          allowed,
			PersistentKeepalive: keepalive,
		})
	}

	mtu := ep.MTU
	if mtu != 0 && (mtu < 1280 || mtu > 9000) {
		mtu = 1420
	}

	id := policyObjectID(subscriptionID, "wg", tag, usedIDs)
	return model.WireGuardTunnel{
		ID:                 id,
		Enabled:            true,
		Name:               tag,
		Address:            addresses,
		PrivateKey:         strings.TrimSpace(ep.PrivateKey),
		ListenPort:         ep.ListenPort,
		MTU:                mtu,
		Peers:              peers,
		SourceSubscription: subscriptionID,
	}, nil
}

func parseKeepaliveSeconds(raw json.RawMessage) int {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return 0
	}
	var secs int
	if json.Unmarshal(raw, &secs) == nil && secs >= 0 && secs <= 65535 {
		return secs
	}
	var durStr string
	if json.Unmarshal(raw, &durStr) == nil {
		if d, err := time.ParseDuration(strings.TrimSpace(durStr)); err == nil {
			s := int(d.Seconds())
			if s >= 0 && s <= 65535 {
				return s
			}
		}
	}
	return 0
}

func convertSingBoxDNSServer(
	srv singBoxDNSServer,
	subscriptionID string,
	usedIDs map[string]bool,
) (model.DNSProfile, string, bool) {
	proto := strings.ToLower(strings.TrimSpace(srv.Type))
	server := strings.TrimSpace(srv.Server)
	port := srv.ServerPort
	path := strings.TrimSpace(srv.Path)
	detour := firstNonEmptyText(srv.Detour, srv.AddressDetour)
	strategy := normalizeStrategy(firstNonEmptyText(srv.Strategy, srv.AddressStrategy))
	tlsSNI := ""
	insecure := false
	if srv.TLS != nil {
		tlsSNI = strings.TrimSpace(srv.TLS.ServerName)
		insecure = srv.TLS.Insecure
	}

	if proto == "" && strings.TrimSpace(srv.Address) != "" {
		addr := strings.TrimSpace(srv.Address)
		switch strings.ToLower(addr) {
		case "local", "fakeip", "rcode://success", "rcode://refused", "rcode://name_error":
			return model.DNSProfile{}, "", false
		}
		if !strings.Contains(addr, "://") {
			addr = "udp://" + addr
		}
		u, err := url.Parse(addr)
		if err != nil || u.Hostname() == "" {
			return model.DNSProfile{}, "", false
		}
		proto = strings.ToLower(u.Scheme)
		server = u.Hostname()
		if p, convErr := strconv.Atoi(u.Port()); convErr == nil {
			port = p
		}
		if u.Path != "" && u.Path != "/" {
			path = u.Path
		}
	}

	switch proto {
	case "udp", "tcp", "tls", "https", "quic", "h3":
	default:
		return model.DNSProfile{}, "", false
	}
	if server == "" || (!isValidPolicyDomain(server) && !isValidIPAddr(server)) {
		return model.DNSProfile{}, "", false
	}
	if port <= 0 || port > 65535 {
		switch proto {
		case "https", "h3":
			port = 443
		case "tls", "quic":
			port = 853
		default:
			port = 53
		}
	}
	if proto == "tls" || proto == "https" || proto == "quic" || proto == "h3" {
		if tlsSNI == "" {
			tlsSNI = server
		}
	} else {
		tlsSNI = ""
		insecure = false
	}
	if proto != "https" && proto != "h3" {
		path = ""
	} else if path != "" && !strings.HasPrefix(path, "/") {
		path = "/" + path
	}

	name := strings.TrimSpace(srv.Tag)
	if name == "" {
		name = strings.ToUpper(proto) + " " + server
	}
	id := policyObjectID(subscriptionID, "dn", name, usedIDs)
	return model.DNSProfile{
		ID:                 id,
		Enabled:            true,
		Name:               name,
		Protocol:           proto,
		Server:             server,
		ServerPort:         port,
		DomainStrategy:     strategy,
		TLSServerName:      tlsSNI,
		Path:               path,
		Insecure:           insecure,
		SourceSubscription: subscriptionID,
	}, detour, true
}

type policyDNSHintRule struct {
	profileID       string
	fullDomains     map[string]bool
	suffixDomains   []string
	subOnlySuffixes []string
	keywords        []string
	regexes         []string
	geoExprs        map[string]bool
	ruleSetIDs      map[string]bool
}

type policyDNSHints struct {
	rules []policyDNSHintRule
}

const subdomainOnlyRegexPrefix = `regexp:(?i)^.+\.`

func buildPolicyDNSHints(
	dnsSection *singBoxDNSSection,
	profileByTag map[string]string,
	remoteRuleSetIDByTag map[string]string,
	localGeoByTag map[string]string,
	rejectedRuleSetTags map[string]bool,
) policyDNSHints {
	if dnsSection == nil {
		return policyDNSHints{}
	}
	var out []policyDNSHintRule
	var addRule func(r singBoxDNSRule)
	addRule = func(r singBoxDNSRule) {
		if r.Invert || r.UnsupportedMatch || r.IPAcceptAny {
			return
		}
		action := strings.ToLower(strings.TrimSpace(r.Action))
		if action != "" && action != "route" {
			return
		}
		if strings.EqualFold(r.Type, "logical") {
			if strings.EqualFold(r.Mode, "or") {
				for _, child := range r.Rules {
					if child.Server == "" {
						child.Server = r.Server
					}
					if child.Action == "" {
						child.Action = r.Action
					}
					addRule(child)
				}
			}
			return
		}
		profileID := profileByTag[strings.TrimSpace(r.Server)]
		if profileID == "" {
			return
		}
		hasDomainSelectors := len(r.Domain)+len(r.DomainSuffix)+len(r.DomainKeyword)+len(r.DomainRegex) > 0
		if hasDomainSelectors && len(r.RuleSet) > 0 {
			// Domain matchers and rule_set matchers on the same sing-box DNS rule
			// are combined with AND; skip as a single-selector positive hint.
			return
		}
		hint := policyDNSHintRule{
			profileID:   profileID,
			fullDomains: map[string]bool{},
			geoExprs:    map[string]bool{},
			ruleSetIDs:  map[string]bool{},
		}
		for _, d := range r.Domain {
			d = strings.ToLower(strings.TrimSpace(d))
			if d != "" {
				hint.fullDomains[d] = true
			}
		}
		for _, ds := range r.DomainSuffix {
			rawDS := strings.ToLower(strings.TrimSpace(ds))
			if strings.HasPrefix(rawDS, ".") {
				bare := strings.TrimPrefix(rawDS, ".")
				if bare != "" {
					hint.subOnlySuffixes = append(hint.subOnlySuffixes, bare)
				}
			} else if rawDS != "" {
				hint.suffixDomains = append(hint.suffixDomains, rawDS)
			}
		}
		for _, kw := range r.DomainKeyword {
			kw = strings.ToLower(strings.TrimSpace(kw))
			if kw != "" {
				hint.keywords = append(hint.keywords, kw)
			}
		}
		for _, re := range r.DomainRegex {
			re = strings.TrimSpace(re)
			if re != "" {
				if _, err := regexp.Compile(re); err == nil {
					hint.regexes = appendUniqueString(hint.regexes, re)
				}
			}
		}
		for _, rsTag := range r.RuleSet {
			rsTag = strings.TrimSpace(rsTag)
			if rejectedRuleSetTags[rsTag] {
				continue
			}
			if rsID, ok := remoteRuleSetIDByTag[rsTag]; ok {
				hint.ruleSetIDs[rsID] = true
				continue
			}
			geoExpr := localGeoByTag[rsTag]
			if geoExpr == "" {
				geoExpr = detectLocalGeoExpression(rsTag, "")
			}
			if geoExpr != "" {
				hint.geoExprs[geoExpr] = true
			}
		}
		if len(hint.fullDomains)+len(hint.suffixDomains)+len(hint.subOnlySuffixes)+len(hint.keywords)+len(hint.regexes)+len(hint.geoExprs)+len(hint.ruleSetIDs) > 0 {
			out = append(out, hint)
		}
	}
	for _, r := range dnsSection.Rules {
		addRule(r)
	}
	return policyDNSHints{rules: out}
}

func (h *policyDNSHints) registerSynthesizedGeo(geoExpr, rsID string) {
	if geoExpr == "" || rsID == "" {
		return
	}
	for i := range h.rules {
		if h.rules[i].geoExprs[geoExpr] {
			h.rules[i].ruleSetIDs[rsID] = true
		}
	}
}

func (h policyDNSHints) matchSingleRuleSet(rsID string) string {
	for _, hint := range h.rules {
		if hint.ruleSetIDs[rsID] {
			return hint.profileID
		}
	}
	return ""
}

func (h policyDNSHints) matchSingleDomain(expr string) string {
	for _, hint := range h.rules {
		switch {
		case strings.HasPrefix(expr, "geosite:"):
			if hint.geoExprs[expr] {
				return hint.profileID
			}
		case strings.HasPrefix(expr, "full:"):
			host := strings.ToLower(strings.TrimPrefix(expr, "full:"))
			if hint.fullDomains[host] ||
				matchesAnyDomainSuffix(host, hint.suffixDomains) ||
				matchesAnySubdomainOnly(host, hint.subOnlySuffixes) ||
				matchesAnySubstring(host, hint.keywords) {
				return hint.profileID
			}
		case strings.HasPrefix(expr, "domain:"):
			host := strings.ToLower(strings.TrimPrefix(expr, "domain:"))
			if matchesAnyDomainSuffix(host, hint.suffixDomains) ||
				matchesAnySubdomainOnly(host, hint.subOnlySuffixes) ||
				matchesAnySubstring(host, hint.keywords) {
				return hint.profileID
			}
		case strings.HasPrefix(expr, subdomainOnlyRegexPrefix) && strings.HasSuffix(expr, "$"):
			rawRe := strings.TrimPrefix(expr, "regexp:")
			quoted := strings.TrimSuffix(strings.TrimPrefix(expr, subdomainOnlyRegexPrefix), "$")
			host := strings.ToLower(strings.ReplaceAll(quoted, `\.`, "."))
			if slices.Contains(hint.regexes, rawRe) ||
				matchesAnyDomainSuffix(host, hint.suffixDomains) ||
				matchesAnyDomainSuffix(host, hint.subOnlySuffixes) ||
				matchesAnySubstring(host, hint.keywords) {
				return hint.profileID
			}
		case strings.HasPrefix(expr, "regexp:"):
			rawRe := strings.TrimPrefix(expr, "regexp:")
			if slices.Contains(hint.regexes, rawRe) {
				return hint.profileID
			}
		default:
			kw := strings.ToLower(expr)
			if kw != "" && !strings.Contains(kw, ":") && matchesAnySubstring(kw, hint.keywords) {
				return hint.profileID
			}
		}
	}
	return ""
}

func matchesAnySubdomainOnly(host string, suffixes []string) bool {
	for _, suffix := range suffixes {
		if strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

func matchesAnyDomainSuffix(host string, suffixes []string) bool {
	for _, suffix := range suffixes {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

func matchesAnySubstring(host string, keywords []string) bool {
	for _, kw := range keywords {
		if strings.Contains(host, kw) {
			return true
		}
	}
	return false
}

type draftPolicyRule struct {
	routeID      string
	routeLabel   string
	dnsProfileID string
	ruleSet      []string
	domainMatch  []string
	ipMatch      []string
	sourceIPCIDR []string
	network      []string
	protocol     []string
	port         []int
	portRange    []string
}

func summarizeDraftPolicyRule(r draftPolicyRule, ruleSetNames map[string]string) string {
	var head string
	extra := 0
	switch {
	case len(r.ruleSet) > 0:
		head = firstNonEmptyText(ruleSetNames[r.ruleSet[0]], r.ruleSet[0])
		extra = len(r.ruleSet) - 1 + len(r.domainMatch) + len(r.ipMatch)
	case len(r.domainMatch) > 0:
		head = strings.TrimPrefix(strings.TrimPrefix(r.domainMatch[0], "full:"), "domain:")
		extra = len(r.domainMatch) - 1 + len(r.ipMatch)
	case len(r.ipMatch) > 0:
		head = r.ipMatch[0]
		extra = len(r.ipMatch) - 1
	case len(r.protocol) > 0:
		head = strings.ToUpper(strings.Join(r.protocol, "/"))
	case len(r.port) > 0:
		head = fmt.Sprintf("port:%d", r.port[0])
		extra = len(r.port) - 1
	case len(r.portRange) > 0:
		head = "port:" + r.portRange[0]
		extra = len(r.portRange) - 1
	case len(r.sourceIPCIDR) > 0:
		head = "src:" + r.sourceIPCIDR[0]
		extra = len(r.sourceIPCIDR) - 1
	case len(r.network) > 0:
		head = strings.ToUpper(strings.Join(r.network, "/"))
	default:
		head = "rule"
	}
	if extra > 0 {
		head = fmt.Sprintf("%s +%d", head, extra)
	}
	if r.routeLabel != "" {
		return sanitizeRuleDisplayName(r.routeLabel + " · " + head)
	}
	return sanitizeRuleDisplayName(head)
}

func sanitizeRuleDisplayName(raw string) string {
	var b strings.Builder
	for _, ch := range strings.TrimSpace(raw) {
		if !unicode.IsControl(ch) {
			b.WriteRune(ch)
		}
	}
	out := b.String()
	if len(out) > 96 {
		out = string([]rune(out)[:48])
	}
	return out
}

func collectUsedIDs(value model.Intent) map[string]bool {
	used := map[string]bool{}
	add := func(id string) {
		if id != "" {
			used[id] = true
		}
	}
	add(value.Main.ID)
	add(value.Bootstrap.ID)
	for _, item := range value.Nodes {
		add(item.ID)
	}
	for _, item := range value.Subscriptions {
		add(item.ID)
	}
	for _, item := range value.Routes {
		add(item.ID)
	}
	for _, item := range value.DNSProfiles {
		add(item.ID)
	}
	for _, item := range value.LocalProxies {
		add(item.ID)
	}
	for _, item := range value.RuleSets {
		add(item.ID)
	}
	for _, item := range value.Rules {
		add(item.ID)
	}
	for _, item := range value.WireGuardTunnels {
		add(item.ID)
	}
	return used
}

// policyObjectID generates a deterministic, strict UCI-safe identifier
// (^[a-z][a-z0-9_]{0,31}$) scoped to subscriptionID and kindPrefix.
func policyObjectID(subscriptionID, kindPrefix, seed string, used map[string]bool) string {
	var subClean strings.Builder
	for _, ch := range strings.ToLower(subscriptionID) {
		switch {
		case ch >= 'a' && ch <= 'z', ch >= '0' && ch <= '9':
			subClean.WriteRune(ch)
		case ch == '_' || ch == '-':
			subClean.WriteByte('_')
		}
		if subClean.Len() >= 10 {
			break
		}
	}
	subPart := strings.Trim(subClean.String(), "_")
	if subPart == "" || !(subPart[0] >= 'a' && subPart[0] <= 'z') {
		subPart = "s" + subPart
		if len(subPart) > 10 {
			subPart = subPart[:10]
		}
	}
	sum := sha256.Sum256([]byte(subscriptionID + "\x00" + kindPrefix + "\x00" + seed))
	hashHex := hex.EncodeToString(sum[:])[:10]
	base := subPart + "_" + kindPrefix + "_" + hashHex
	if len(base) > 30 {
		base = base[:30]
	}
	return uniqueSimpleID(base, used)
}

func uniqueSimpleID(base string, used map[string]bool) string {
	if !used[base] {
		used[base] = true
		return base
	}
	for i := 2; ; i++ {
		suffix := "_" + strconv.Itoa(i)
		maxBase := 32 - len(suffix)
		prefix := base
		if len(prefix) > maxBase {
			prefix = prefix[:maxBase]
		}
		candidate := prefix + suffix
		if !used[candidate] {
			used[candidate] = true
			return candidate
		}
	}
}

func findRouteByKind(routes []model.Route, kind string) string {
	for _, r := range routes {
		if r.Enabled && r.Kind == kind {
			return r.ID
		}
	}
	for _, r := range routes {
		if r.Kind == kind {
			return r.ID
		}
	}
	return ""
}

func firstEnabledDNSProfileID(profiles []model.DNSProfile) string {
	for _, p := range profiles {
		if p.Enabled && p.ID != "" {
			return p.ID
		}
	}
	return ""
}

func detectLocalGeoExpression(tag, path string) string {
	for _, raw := range []string{tag, path} {
		v := strings.ToLower(strings.TrimSpace(raw))
		if v == "" {
			continue
		}
		v = strings.TrimSuffix(v, ".srs")
		v = strings.TrimSuffix(v, ".json")
		if idx := strings.LastIndexByte(v, '/'); idx >= 0 {
			v = v[idx+1:]
		}
		switch {
		case strings.HasPrefix(v, "geosite:"):
			cat := strings.TrimPrefix(v, "geosite:")
			if model.ValidGeoCategory(cat) {
				return "geosite:" + cat
			}
		case strings.HasPrefix(v, "geoip:"):
			cat := strings.TrimPrefix(v, "geoip:")
			if model.ValidGeoCategory(cat) {
				return "geoip:" + cat
			}
		case strings.HasPrefix(v, "geosite-"):
			cat := strings.TrimPrefix(v, "geosite-")
			if model.ValidGeoCategory(cat) {
				return "geosite:" + cat
			}
		case strings.HasPrefix(v, "geoip-"):
			cat := strings.TrimPrefix(v, "geoip-")
			if model.ValidGeoCategory(cat) {
				return "geoip:" + cat
			}
		case strings.HasPrefix(v, "steer-geosite-"):
			cat := strings.TrimPrefix(v, "steer-geosite-")
			if model.ValidGeoCategory(cat) {
				return "geosite:" + cat
			}
		case strings.HasPrefix(v, "steer-geoip-"):
			cat := strings.TrimPrefix(v, "steer-geoip-")
			if model.ValidGeoCategory(cat) {
				return "geoip:" + cat
			}
		}
	}
	return ""
}

func detectSteerHostedGeoURL(tag, rawURL string) string {
	lower := strings.ToLower(strings.TrimSpace(rawURL))
	if strings.Contains(lower, "/steer/geodata/") {
		return detectLocalGeoExpression(tag, lower)
	}
	return ""
}

func normalizeSteerDuration(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	if strings.HasSuffix(s, "d") {
		if days, err := strconv.Atoi(strings.TrimSuffix(s, "d")); err == nil && days > 0 {
			return strconv.Itoa(days*24) + "h"
		}
	}
	for _, unit := range []string{"ms", "s", "m", "h"} {
		if strings.HasSuffix(s, unit) {
			num := strings.TrimSuffix(s, unit)
			if n, err := strconv.Atoi(num); err == nil && n > 0 {
				return strconv.Itoa(n) + unit
			}
		}
	}
	if d, err := time.ParseDuration(s); err == nil && d > 0 {
		secs := int(d.Seconds())
		if secs > 0 {
			if secs%3600 == 0 {
				return strconv.Itoa(secs/3600) + "h"
			}
			if secs%60 == 0 {
				return strconv.Itoa(secs/60) + "m"
			}
			return strconv.Itoa(secs) + "s"
		}
	}
	return ""
}

func normalizeStrategy(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	switch s {
	case "prefer_ipv4", "prefer_ipv6", "ipv4_only", "ipv6_only":
		return s
	default:
		return ""
	}
}

func normalizeIPOrCIDR(raw string, requirePrefix bool) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if p, err := netip.ParsePrefix(s); err == nil {
		return p.Masked().String()
	}
	if addr, err := netip.ParseAddr(s); err == nil {
		addr = addr.Unmap()
		if requirePrefix {
			return netip.PrefixFrom(addr, addr.BitLen()).String()
		}
		return addr.String()
	}
	return ""
}

func normalizeStrictPortRange(raw string) string {
	s := strings.ReplaceAll(strings.TrimSpace(raw), "-", ":")
	parts := strings.Split(s, ":")
	if len(parts) != 2 {
		return ""
	}
	first, err1 := strconv.Atoi(strings.TrimSpace(parts[0]))
	last, err2 := strconv.Atoi(strings.TrimSpace(parts[1]))
	if err1 != nil || err2 != nil || first < 1 || last > 65535 || first > last {
		return ""
	}
	return strconv.Itoa(first) + ":" + strconv.Itoa(last)
}

func isValidIPAddr(raw string) bool {
	_, err := netip.ParseAddr(strings.TrimSpace(raw))
	return err == nil
}

func isValidPolicyDomain(value string) bool {
	if value == "" || len(value) > 253 {
		return false
	}
	for _, label := range strings.Split(value, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, r := range label {
			if !((r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-') {
				return false
			}
		}
	}
	return true
}

func appendUniqueString(slice []string, value string) []string {
	if slices.Contains(slice, value) {
		return slice
	}
	return append(slice, value)
}

func firstNonEmptyText(values ...string) string {
	for _, v := range values {
		if trimmed := strings.TrimSpace(v); trimmed != "" {
			return trimmed
		}
	}
	return ""
}
