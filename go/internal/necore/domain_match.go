// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/common/srs"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/route/rule"
	singjson "github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
)

// Only the compiler can provide this document. Do not accept arbitrary resolver
// URLs, rule set paths, outbound tags or raw sing-box JSON from a diagnostic request.
type domainObject struct {
	Tag, Type, Server, Detour, Default string
	Port                               uint16 `json:"server_port"`
	Outbounds                          []string
}
type domainSection struct {
	Final   string
	Rules   []json.RawMessage
	Servers []domainObject
}
type domainDocument struct {
	DNS, Route           domainSection
	Outbounds, Endpoints []domainObject
}
type domainSource struct {
	router      adapter.Router
	outbounds   adapter.OutboundManager
	seeds       map[string]string
	preselected map[string]string
}

// The native rule matcher asks the router only for rule sets. Offline previews
// can read the bundled seed; they never download a remote list or open cache.db.
type previewRuleSets struct {
	adapter.Router
	paths map[string]string
	sets  map[string]adapter.RuleSet
}

func (p *previewRuleSets) RuleSet(tag string) (adapter.RuleSet, bool) {
	if set, ok := p.sets[tag]; ok {
		return set, set != nil
	}
	p.sets[tag] = nil
	path := p.paths[tag]
	if path == "" {
		return nil, false
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer file.Close()
	binary, err := srs.Read(file, false)
	if err != nil {
		return nil, false
	}
	plain, err := binary.Upgrade()
	if err != nil {
		return nil, false
	}
	set, err := rule.NewLocalRuleSet(context.Background(), log.NewNOPFactory().Logger(), tag, option.RuleSet{Type: "inline", InlineOptions: plain})
	if err != nil {
		return nil, false
	}
	p.sets[tag] = set
	return set, true
}

type diagnosticRule struct {
	Action, Server, Outbound, Tag string
	Race                          bool
	Inbound                       []string
	matcher                       adapter.Rule
	missing                       string
	uncertain                     bool
}

// Use sing-box's compiled condition semantics (including logical rules, regex,
// domain suffix boundaries, rule sets and port ranges), not a second DSL.
func diagnosticRules(ctx context.Context, raw []json.RawMessage, isDNS bool) []diagnosticRule {
	result := make([]diagnosticRule, len(raw))
	logger := log.NewNOPFactory().Logger()
	for i, data := range raw {
		d := &result[i]
		if err := json.Unmarshal(data, d); err != nil {
			d.missing = "规则格式无法识别"
			continue
		}
		// Responses require a live exchange. The first matching evaluate
		// is the group's prediction, never a claim about the actual winner.
		if isDNS && d.Action == "respond" {
			continue
		}
		if d.Action == "sniff" || d.Action == "resolve" || d.Action == "route-options" {
			continue
		}
		if len(d.Inbound) > 0 && !slices.Contains(d.Inbound, "steer-tun") {
			continue
		}
		var err error
		if isDNS {
			var opts option.DNSRule
			opts, err = singjson.UnmarshalExtendedContext[option.DNSRule](ctx, data)
			if err == nil {
				d.matcher, err = rule.NewDNSRule(ctx, logger, opts, true, false)
			}
		} else {
			var opts option.Rule
			opts, err = singjson.UnmarshalExtendedContext[option.Rule](ctx, data)
			if err == nil {
				d.matcher, err = rule.NewRule(ctx, logger, opts, true)
			}
		}
		if err != nil {
			d.matcher = nil
			d.missing = "规则无法推演"
			continue
		}
		if d.matcher.Start() != nil {
			_ = d.matcher.Close()
			d.matcher = nil
			d.missing = "规则集不可用"
			continue
		}
		// Steer never has the original packet payload or the source address here.
		text := string(data)
		d.uncertain = strings.Contains(text, `"source_ip_cidr"`) || strings.Contains(text, `"protocol"`) || strings.Contains(text, `"process_name"`)
	}
	return result
}

func closeDiagnosticRules(items []diagnosticRule) {
	for _, item := range items {
		if item.matcher != nil {
			_ = item.matcher.Close()
		}
	}
}

func decideDomain(items []diagnosticRule, final string, meta adapter.InboundContext) (domainDecision, string) {
	d := domainDecision{Action: "route"}
	for i, item := range items {
		if item.missing != "" && d.Uncertain == "" {
			d.Uncertain = fmt.Sprintf("第 %d 条%s，后续结果仅供参考", i+1, item.missing)
		}
		if item.matcher == nil {
			continue
		}
		probe := meta
		if !item.matcher.Match(&probe) {
			if item.uncertain && d.Uncertain == "" {
				d.Uncertain = fmt.Sprintf("第 %d 条依赖来源或嗅探结果", i+1)
			}
			continue
		}
		d.Index = i + 1
		d.Condition = item.matcher.String()
		if chars := []rune(d.Condition); len(chars) > 156 {
			d.Condition = string(chars[:156]) + "…"
		}
		if item.Action != "" {
			d.Action = item.Action
		}
		if meta.QueryType != 0 {
			return d, item.Server
		}
		return d, item.Outbound
	}
	return d, final
}

func (s domainSource) path(objects map[string]domainObject, tag, network string) []domainStep {
	var steps []domainStep
	seen := make(map[string]bool)
	for tag != "" && !seen[tag] && len(steps) < 20 {
		seen[tag] = true
		v, found := objects[tag]
		step := domainStep{Tag: tag, Kind: v.Type}
		next := v.Detour
		if !found {
			step.Choice = "unknown"
		} else if v.Type == "selector" || v.Type == "urltest" {
			next = ""
			switch {
			case s.outbounds != nil:
				ob, _ := s.outbounds.Outbound(tag)
				if group, ok := ob.(adapter.OutboundGroup); ok {
					if target := group.Selected(network); target != nil {
						next = target.Tag()
						step.Choice = "live"
					}
				}
				if next == "" {
					step.Choice = "unknown"
				}
			case v.Type == "urltest":
				step.Choice = "auto"
			case s.preselected[tag] != "" && slices.Contains(v.Outbounds, s.preselected[tag]):
				next = s.preselected[tag]
				step.Choice = "pending"
			case len(v.Outbounds) > 0:
				next = v.Default
				if next == "" {
					next = v.Outbounds[0]
				}
				if len(v.Outbounds) > 1 {
					step.Choice = "default"
				}
			default:
				step.Choice = "unknown"
			}
		} else if v.Detour != "" {
			step.Choice = "detour"
		}
		steps = append(steps, step)
		tag = next
	}
	return steps
}

func resolverName(v domainObject) string {
	addr := v.Server
	if v.Port != 0 {
		addr = net.JoinHostPort(addr, strconv.Itoa(int(v.Port)))
	}
	return strings.TrimSpace(strings.ToUpper(v.Type) + " " + addr)
}

func (s domainSource) report(req OperationRequest, data []byte, answers []domainAnswer) OperationResponse {
	var doc domainDocument
	if err := json.Unmarshal(data, &doc); err != nil || len(doc.DNS.Servers) == 0 || len(doc.Outbounds) == 0 {
		return errResp("无法读取诊断所需的配置")
	}
	targetIP, ipErr := netip.ParseAddr(req.Target)
	isIP := ipErr == nil
	if isIP {
		targetIP = targetIP.Unmap()
		req.Target = targetIP.String()
	}
	result := domainReport{Host: req.Target, Loaded: s.router != nil, DNS: []domainDecision{}, Answers: answers}
	router := s.router
	if router == nil {
		local := &previewRuleSets{paths: s.seeds, sets: map[string]adapter.RuleSet{}}
		defer func() {
			for _, set := range local.sets {
				if set != nil {
					_ = set.Close()
				}
			}
		}()
		router = local
	}
	ctx := service.ContextWith[adapter.Router](context.Background(), router)
	routeRules := diagnosticRules(ctx, doc.Route.Rules, false)
	defer closeDiagnosticRules(routeRules)
	objects := map[string]domainObject{}
	for _, v := range append(doc.Outbounds, doc.Endpoints...) {
		objects[v.Tag] = v
	}
	if isIP {
		meta := adapter.InboundContext{
			Inbound:     "steer-tun",
			InboundType: "tun",
			Network:     req.Kind,
			Destination: M.Socksaddr{Addr: targetIP, Port: req.Port},
			IPVersion:   4,
		}
		if targetIP.Is6() {
			meta.IPVersion = 6
		}
		d, outbound := decideDomain(routeRules, doc.Route.Final, meta)
		d.Steps = s.path(objects, outbound, req.Kind)
		result.Routes = append(result.Routes, domainRoute{IP: targetIP.String(), Decision: d})
		return okPayload(result)
	}
	dnsRules := diagnosticRules(ctx, doc.DNS.Rules, true)
	defer closeDiagnosticRules(dnsRules)
	byTag := map[string]domainObject{}
	for _, v := range doc.DNS.Servers {
		byTag[v.Tag] = v
	}
	for i := range result.Answers {
		for j, attempt := range result.Answers[i].Attempts {
			if v, ok := byTag[attempt.Server]; ok {
				result.Answers[i].Attempts[j].Server = resolverName(v)
			}
		}
	}
	for _, kind := range []uint16{dns.TypeA, dns.TypeAAAA} {
		meta := adapter.InboundContext{Inbound: "steer-tun", InboundType: "tun", Domain: req.Target, Network: "udp", QueryType: kind, IPVersion: 4}
		if kind == dns.TypeAAAA {
			meta.IPVersion = 6
		}
		d, server := decideDomain(dnsRules, doc.DNS.Final, meta)
		d.Server = server
		for _, v := range doc.DNS.Servers {
			if v.Tag != server {
				continue
			}
			d.Resolver = resolverName(v)
			if d.Action == "evaluate" && d.Index > 0 {
				names := []string{}
				strategy := "主备"
				prefix := strings.TrimSuffix(dnsRules[d.Index-1].Tag, "-0") + "-"
				for _, item := range dnsRules[d.Index-1:] {
					if item.Action == "respond" {
						if item.Race {
							strategy = "并行择优"
						}
						continue
					}
					if item.Action != "evaluate" || !strings.HasPrefix(item.Tag, prefix) {
						break
					}
					names = append(names, resolverName(byTag[item.Server]))
				}
				d.Resolver = strategy + " · " + strings.Join(names, "、")
			}
			network := "tcp"
			if v.Type == "udp" || v.Type == "quic" || v.Type == "h3" {
				network = "udp"
			}
			d.Steps = s.path(objects, v.Detour, network)
			break
		}
		result.DNS = append(result.DNS, d)
	}
	var addresses []string
	for _, a := range answers {
		for _, ip := range a.Addresses {
			if !slices.Contains(addresses, ip) {
				addresses = append(addresses, ip)
			}
		}
	}
	if len(addresses) == 0 {
		addresses = []string{""}
	}
	for _, raw := range addresses {
		meta := adapter.InboundContext{Inbound: "steer-tun", InboundType: "tun", Domain: req.Target, Network: req.Kind, Destination: M.Socksaddr{Port: req.Port, Fqdn: req.Target}}
		if ip, err := netip.ParseAddr(raw); err == nil {
			meta.Destination = M.Socksaddr{Addr: ip, Port: req.Port}
			meta.IPVersion = 4
			if ip.Is6() {
				meta.IPVersion = 6
			}
		}
		d, outbound := decideDomain(routeRules, doc.Route.Final, meta)
		d.Steps = s.path(objects, outbound, req.Kind)
		result.Routes = append(result.Routes, domainRoute{IP: raw, Decision: d})
	}
	return okPayload(result)
}
