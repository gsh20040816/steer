// SPDX-License-Identifier: GPL-3.0-or-later

package uistate

import (
	"encoding/json"
	"slices"
	"strings"

	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
)

// DiffChange describes one semantic difference between the active runtime
// configuration and a candidate configuration without exposing secrets.
type DiffChange struct {
	Section string   `json:"section"`
	Action  string   `json:"action"`
	ID      string   `json:"id,omitempty"`
	Name    string   `json:"name,omitempty"`
	Fields  []string `json:"fields,omitempty"`
}

// IntentDiff is the platform-neutral semantic diff shown before Apply.
type IntentDiff struct {
	HasActive     bool         `json:"has_active"`
	HasChanges    bool         `json:"has_changes"`
	WillRestart   bool         `json:"will_restart"`
	HotSwitchOnly bool         `json:"hot_switch_only"`
	Changes       []DiffChange `json:"changes"`
}

// BuildDiff compares an optional active Intent against a candidate Intent and
// reports semantic configuration changes plus whether Apply will restart/reload
// the data plane.
func BuildDiff(active *model.Intent, candidate model.Intent, options compiler.Options) IntentDiff {
	hasActive := active != nil && active.Main.Enabled
	if !hasActive {
		if !candidate.Main.Enabled {
			return IntentDiff{HasActive: false, HasChanges: false, WillRestart: false, Changes: []DiffChange{}}
		}
		changes := diffIntents(model.Intent{}, candidate)
		return IntentDiff{
			HasActive:   false,
			HasChanges:  len(changes) > 0,
			WillRestart: true,
			Changes:     changes,
		}
	}

	changes := diffIntents(*active, candidate)
	hasChanges := len(changes) > 0

	willRestart := false
	if !candidate.Main.Enabled {
		willRestart = true
	} else {
		activeCompiled := compiler.Compile(*active, options)
		candCompiled := compiler.Compile(candidate, options)
		willRestart = !jsonEqual(active.Main.Bypass, candidate.Main.Bypass) ||
			active.Main.DefaultInterface != candidate.Main.DefaultInterface ||
			!jsonEqual(activeCompiled.SingBox, candCompiled.SingBox)
	}

	return IntentDiff{
		HasActive:     true,
		HasChanges:    hasChanges,
		WillRestart:   willRestart,
		HotSwitchOnly: hasChanges && !willRestart,
		Changes:       changes,
	}
}

func jsonEqual(a, b any) bool {
	encodedA, errA := json.Marshal(a)
	encodedB, errB := json.Marshal(b)
	if errA != nil || errB != nil {
		return false
	}
	return string(encodedA) == string(encodedB)
}

func diffIntents(oldVal, newVal model.Intent) []DiffChange {
	changes := []DiffChange{}

	if fields := diffMain(oldVal.Main, newVal.Main); len(fields) > 0 {
		changes = append(changes, DiffChange{Section: "main", Action: "modified", ID: newVal.Main.ID, Fields: fields})
	}
	if fields := diffBootstrap(oldVal.Bootstrap, newVal.Bootstrap); len(fields) > 0 {
		changes = append(changes, DiffChange{Section: "bootstrap", Action: "modified", ID: newVal.Bootstrap.ID, Fields: fields})
	}

	changes = append(changes, diffCollection(
		"nodes", oldVal.Nodes, newVal.Nodes,
		func(n model.Node) string { return n.ID },
		func(n model.Node) string { return firstNonEmpty(n.Name, n.Server, n.ID) },
		diffNode, false,
	)...)
	changes = append(changes, diffCollection(
		"subscriptions", oldVal.Subscriptions, newVal.Subscriptions,
		func(s model.Subscription) string { return s.ID },
		func(s model.Subscription) string { return firstNonEmpty(s.Name, s.ID) },
		diffSubscription, false,
	)...)
	changes = append(changes, diffCollection(
		"routes", oldVal.Routes, newVal.Routes,
		func(r model.Route) string { return r.ID },
		func(r model.Route) string { return firstNonEmpty(r.Name, r.ID) },
		diffRoute, false,
	)...)
	changes = append(changes, diffCollection(
		"dns_profiles", oldVal.DNSProfiles, newVal.DNSProfiles,
		func(d model.DNSProfile) string { return d.ID },
		func(d model.DNSProfile) string { return firstNonEmpty(d.Name, d.Server, d.ID) },
		diffDNSProfile, false,
	)...)
	changes = append(changes, diffCollection(
		"local_proxies", oldVal.LocalProxies, newVal.LocalProxies,
		func(p model.LocalProxy) string { return p.ID },
		func(p model.LocalProxy) string { return firstNonEmpty(p.Name, p.ID) },
		diffLocalProxy, false,
	)...)
	changes = append(changes, diffCollection(
		"wireguard_tunnels", oldVal.WireGuardTunnels, newVal.WireGuardTunnels,
		func(w model.WireGuardTunnel) string { return w.ID },
		func(w model.WireGuardTunnel) string { return firstNonEmpty(w.Name, w.ID) },
		diffWireGuard, false,
	)...)
	changes = append(changes, diffCollection(
		"rule_sets", oldVal.RuleSets, newVal.RuleSets,
		func(rs model.RuleSet) string { return rs.ID },
		func(rs model.RuleSet) string { return firstNonEmpty(rs.Name, rs.ID) },
		diffRuleSet, false,
	)...)
	changes = append(changes, diffCollection(
		"rules", oldVal.Rules, newVal.Rules,
		func(r model.Rule) string { return r.ID },
		func(r model.Rule) string { return firstNonEmpty(r.Name, r.ID) },
		diffRule, true,
	)...)

	return changes
}

func diffCollection[T any](
	section string,
	oldItems, newItems []T,
	idOf func(T) string,
	nameOf func(T) string,
	diffFn func(T, T) []string,
	detectReorder bool,
) []DiffChange {
	oldByID := make(map[string]T, len(oldItems))
	oldOrder := make([]string, 0, len(oldItems))
	for _, item := range oldItems {
		id := idOf(item)
		oldByID[id] = item
		oldOrder = append(oldOrder, id)
	}
	newByID := make(map[string]T, len(newItems))
	newOrder := make([]string, 0, len(newItems))
	var out []DiffChange
	for _, item := range newItems {
		id := idOf(item)
		newByID[id] = item
		newOrder = append(newOrder, id)
		oldItem, exists := oldByID[id]
		if !exists {
			out = append(out, DiffChange{Section: section, Action: "added", ID: id, Name: nameOf(item)})
			continue
		}
		if fields := diffFn(oldItem, item); len(fields) > 0 {
			out = append(out, DiffChange{Section: section, Action: "modified", ID: id, Name: nameOf(item), Fields: fields})
		}
	}
	for _, item := range oldItems {
		id := idOf(item)
		if _, exists := newByID[id]; !exists {
			out = append(out, DiffChange{Section: section, Action: "removed", ID: id, Name: nameOf(item)})
		}
	}
	if detectReorder && sharedOrderChanged(oldOrder, newOrder) {
		out = append(out, DiffChange{Section: section, Action: "reordered"})
	}
	return out
}

func sharedOrderChanged(oldOrder, newOrder []string) bool {
	newSet := make(map[string]bool, len(newOrder))
	for _, id := range newOrder {
		newSet[id] = true
	}
	oldShared := make([]string, 0, len(oldOrder))
	oldSet := make(map[string]bool, len(oldOrder))
	for _, id := range oldOrder {
		if newSet[id] {
			oldShared = append(oldShared, id)
			oldSet[id] = true
		}
	}
	newShared := make([]string, 0, len(newOrder))
	for _, id := range newOrder {
		if oldSet[id] {
			newShared = append(newShared, id)
		}
	}
	return !slices.Equal(oldShared, newShared)
}

func diffMain(a, b model.Main) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.LogLevel != b.LogLevel {
		fields = append(fields, "log_level")
	}
	if a.ProbeDirectURL != b.ProbeDirectURL || a.ProbeProxyURL != b.ProbeProxyURL || a.SpeedtestProxyURL != b.SpeedtestProxyURL {
		fields = append(fields, "probe_urls")
	}
	if !jsonEqual(a.DNSGroups, b.DNSGroups) {
		fields = append(fields, "dns_groups")
	}
	if !jsonEqual(a.SelectorAutos, b.SelectorAutos) {
		fields = append(fields, "selector_autos")
	}
	if a.DNSCacheCapacity != b.DNSCacheCapacity || a.DNSCachePersist != b.DNSCachePersist || a.DNSOptimisticCache != b.DNSOptimisticCache {
		fields = append(fields, "dns_cache")
	}
	if a.DefaultInterface != b.DefaultInterface {
		fields = append(fields, "default_interface")
	}
	if !slices.Equal(a.InfraDomains, b.InfraDomains) {
		fields = append(fields, "infra_domains")
	}
	if !jsonEqual(a.Bypass, b.Bypass) {
		fields = append(fields, "bypass")
	}
	return fields
}

func diffBootstrap(a, b model.Bootstrap) []string {
	var fields []string
	if a.Protocol != b.Protocol {
		fields = append(fields, "protocol")
	}
	if a.Server != b.Server || a.ServerPort != b.ServerPort {
		fields = append(fields, "server")
	}
	if a.Strategy != b.Strategy {
		fields = append(fields, "strategy")
	}
	return fields
}

func diffNode(a, b model.Node) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.Type != b.Type {
		fields = append(fields, "type")
	}
	if a.Server != b.Server || a.ServerPort != b.ServerPort {
		fields = append(fields, "server")
	}
	if a.DomainStrategy != b.DomainStrategy {
		fields = append(fields, "domain_strategy")
	}
	if !jsonEqual(a.NodeCredentials, b.NodeCredentials) || a.ObfsPassword != b.ObfsPassword {
		fields = append(fields, "credentials")
	}
	if a.NodeTransport != b.NodeTransport {
		fields = append(fields, "transport")
	}
	aProto, bProto := a.NodeProtocol, b.NodeProtocol
	aProto.ObfsPassword, bProto.ObfsPassword = "", ""
	if !jsonEqual(aProto, bProto) {
		fields = append(fields, "protocol")
	}
	if !jsonEqual(a.NodeTLS, b.NodeTLS) {
		fields = append(fields, "tls")
	}
	return fields
}

func diffSubscription(a, b model.Subscription) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.URL != b.URL {
		fields = append(fields, "url")
	}
	if a.Mode != b.Mode {
		fields = append(fields, "mode")
	}
	if a.DownloadRoute != b.DownloadRoute {
		fields = append(fields, "download_route")
	}
	if a.AppliesNodes() != b.AppliesNodes() {
		fields = append(fields, "auto_apply_nodes")
	}
	if a.AppliesRules() != b.AppliesRules() {
		fields = append(fields, "auto_apply_rules")
	}
	if a.UpdateInterval != b.UpdateInterval {
		fields = append(fields, "update_interval")
	}
	return fields
}

func diffRoute(a, b model.Route) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.Kind != b.Kind {
		fields = append(fields, "kind")
	}
	if a.Tunnel != b.Tunnel {
		fields = append(fields, "tunnel")
	}
	if !slices.Equal(a.Members, b.Members) {
		fields = append(fields, "members")
	}
	if !slices.Equal(a.PrimaryNodes(), b.PrimaryNodes()) || a.Selection != b.Selection {
		fields = append(fields, "nodes")
	}
	if !slices.Equal(a.UDPNodePool(), b.UDPNodePool()) {
		fields = append(fields, "udp_nodes")
	}
	if a.Detour != b.Detour {
		fields = append(fields, "detour")
	}
	return fields
}

func diffDNSProfile(a, b model.DNSProfile) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.Protocol != b.Protocol {
		fields = append(fields, "protocol")
	}
	if a.Server != b.Server || a.ServerPort != b.ServerPort {
		fields = append(fields, "server")
	}
	if a.QueryRoute != b.QueryRoute {
		fields = append(fields, "query_route")
	}
	if a.DomainStrategy != b.DomainStrategy {
		fields = append(fields, "domain_strategy")
	}
	if a.TLSServerName != b.TLSServerName || a.Path != b.Path || a.Insecure != b.Insecure {
		fields = append(fields, "tls")
	}
	return fields
}

func diffLocalProxy(a, b model.LocalProxy) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.Protocol != b.Protocol {
		fields = append(fields, "protocol")
	}
	if a.Listen != b.Listen || a.ListenPort != b.ListenPort {
		fields = append(fields, "listen")
	}
	if a.Username != b.Username || a.Password != b.Password {
		fields = append(fields, "credentials")
	}
	return fields
}

func diffWireGuard(a, b model.WireGuardTunnel) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.PrivateKey != b.PrivateKey {
		fields = append(fields, "credentials")
	}
	if !slices.Equal(a.Address, b.Address) || a.ListenPort != b.ListenPort || a.MTU != b.MTU {
		fields = append(fields, "interface")
	}
	if a.EndpointStrategy != b.EndpointStrategy {
		fields = append(fields, "endpoint_strategy")
	}
	if !jsonEqual(a.Peers, b.Peers) {
		fields = append(fields, "peers")
	}
	if !jsonEqual(a.Access, b.Access) {
		fields = append(fields, "remote_access")
	}
	return fields
}

func diffRuleSet(a, b model.RuleSet) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.Format != b.Format {
		fields = append(fields, "format")
	}
	if a.URL != b.URL {
		fields = append(fields, "url")
	}
	if a.Detour != b.Detour {
		fields = append(fields, "detour")
	}
	if a.UpdateInterval != b.UpdateInterval {
		fields = append(fields, "update_interval")
	}
	return fields
}

func diffRule(a, b model.Rule) []string {
	var fields []string
	if a.Enabled != b.Enabled {
		fields = append(fields, "enabled")
	}
	if a.Name != b.Name {
		fields = append(fields, "name")
	}
	if a.DNSProfile != b.DNSProfile {
		fields = append(fields, "dns_profile")
	}
	if a.Route != b.Route {
		fields = append(fields, "route")
	}
	if a.AllowedIPs != b.AllowedIPs ||
		!slices.Equal(a.Inbound, b.Inbound) ||
		!slices.Equal(a.RuleSet, b.RuleSet) ||
		!slices.Equal(a.DomainMatch, b.DomainMatch) ||
		!slices.Equal(a.IPMatch, b.IPMatch) ||
		!slices.Equal(a.SourceIPCIDR, b.SourceIPCIDR) ||
		!slices.Equal(a.SourceMACAddress, b.SourceMACAddress) ||
		!slices.Equal(a.Network, b.Network) ||
		!slices.Equal(a.Protocol, b.Protocol) ||
		!slices.Equal(a.Port, b.Port) ||
		!slices.Equal(a.PortRange, b.PortRange) {
		fields = append(fields, "match")
	}
	return fields
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
