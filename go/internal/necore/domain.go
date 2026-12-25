// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"golang.org/x/net/idna"
)

// The wire format deliberately excludes the document, resolver URLs, headers,
// node credentials, and raw network errors. Predictions and observations are separate.
type domainReport struct {
	Host    string           `json:"host"`
	Loaded  bool             `json:"loaded"`
	DNS     []domainDecision `json:"dns"`
	Answers []domainAnswer   `json:"answers,omitempty"`
	Routes  []domainRoute    `json:"routes"`
}
type domainAnswer struct {
	TTL          *uint32      `json:"ttl,omitempty"`
	Attempts     []dnsAttempt `json:"attempts,omitempty"`
	Type         string       `json:"type"`
	State        string       `json:"state"`
	Addresses    []string     `json:"addresses"`
	Milliseconds int64        `json:"milliseconds"`
}
type domainRoute struct {
	IP       string         `json:"ip"`
	Decision domainDecision `json:"decision"`
}
type domainDecision struct {
	Index     int          `json:"index"` // 1-based in the final JSON, zero means final
	Condition string       `json:"condition"`
	Action    string       `json:"action"`
	Server    string       `json:"server"`
	Resolver  string       `json:"resolver"`
	Steps     []domainStep `json:"steps,omitempty"`
	Uncertain string       `json:"uncertain"`
}
type domainStep struct {
	Tag    string `json:"tag"`
	Kind   string `json:"kind"`
	Choice string `json:"choice"`
}

func diagnosticHost(s string) string {
	if len(s) > 1024 {
		return ""
	}
	ascii, err := idna.Lookup.ToASCII(strings.TrimSpace(s))
	h := strings.ToLower(strings.TrimSuffix(ascii, "."))
	if err != nil || len(h) > 253 || !strings.Contains(h, ".") || strings.Trim(h, "0123456789.") == "" {
		return ""
	}
	for _, label := range strings.Split(h, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return ""
		}
		for _, c := range label {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
				return ""
			}
		}
	}
	return h
}

func diagnosticTarget(s string) (string, bool) {
	trimmed := strings.TrimSpace(s)
	if len(trimmed) == 0 || len(trimmed) > 1024 {
		return "", false
	}
	bracketed := strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]")
	inner := trimmed
	if bracketed {
		inner = trimmed[1 : len(trimmed)-1]
	}
	if addr, err := netip.ParseAddr(inner); err == nil {
		if addr.Zone() != "" || (bracketed && !strings.Contains(inner, ":")) {
			return "", false
		}
		return addr.Unmap().String(), true
	}
	if bracketed {
		return "", false
	}
	if host := diagnosticHost(trimmed); host != "" {
		return host, false
	}
	return "", false
}

func validDomainRequest(req OperationRequest) bool {
	return req.Port != 0 && (req.Kind == "tcp" || req.Kind == "udp") && req.Target != ""
}

func querySystem(ctx context.Context, raw string) OperationResponse {
	host := diagnosticHost(raw)
	if host == "" {
		return errResp("请输入完整域名")
	}
	return okPayload(systemLookup(ctx, host))
}

// Only requested explicitly, in the application process. Never a fallback for the tunnel.
func systemLookup(parent context.Context, host string) domainAnswer {
	ctx, cancel := context.WithTimeout(parent, 5*time.Second)
	defer cancel()
	start := time.Now()
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host+".")
	answer := domainAnswer{Type: "system", State: "OK", Addresses: []string{}, Milliseconds: time.Since(start).Milliseconds()}
	if err != nil {
		answer.State = "解析失败"
		if ctx.Err() != nil {
			answer.State = "超时"
		}
		return answer
	}
	for _, ip := range ips {
		answer.add(ip.Unmap())
	}
	if len(answer.Addresses) == 0 {
		answer.State = "无地址"
	}
	return answer
}

func (a *domainAnswer) add(ip netip.Addr) {
	if ip.IsValid() && len(a.Addresses) < 16 && !slices.Contains(a.Addresses, ip.String()) {
		a.Addresses = append(a.Addresses, ip.String())
	}
}

func previewDomain(ctx context.Context, paths EnvironmentPaths, req OperationRequest) OperationResponse {
	target, isIP := diagnosticTarget(req.Target)
	req.Target = target
	if !validDomainRequest(req) {
		return errResp("请检查域名或 IP、协议和端口")
	}
	preview, err := buildConfigurationPreview(paths, req.Document)
	if err != nil {
		return errResp(err.Error())
	}
	data, err := json.Marshal(preview.doc)
	if err != nil {
		return errResp("无法生成配置预览")
	}
	source := domainSource{seeds: make(map[string]string)}
	for _, geo := range preview.geo {
		source.seeds[geo.Tag] = geo.InitialPath
	}
	// Read, but never consume, preselected exits. Ignore stale or disabled targets.
	if paths.StateDirectory != "" {
		var pending nextExits
		if raw, e := os.ReadFile(filepath.Join(paths.StateDirectory, "next-exits-v1.json")); e == nil && json.Unmarshal(raw, &pending) == nil {
			source.preselected = pending.resolve(preview.value)
		}
	}
	var answers []domainAnswer
	if req.QuerySystem && !isIP {
		answers = []domainAnswer{systemLookup(ctx, req.Target)}
	}
	return source.report(req, data, answers)
}

type dnsExchanger interface {
	Exchange(context.Context, *dns.Msg, adapter.DNSQueryOptions) (*dns.Msg, error)
}

func lookupType(ctx context.Context, router dnsExchanger, host string, kind uint16) domainAnswer {
	start := time.Now()
	msg := new(dns.Msg).SetQuestion(dns.Fqdn(host), kind)
	meta := &adapter.InboundContext{Inbound: "steer-tun", InboundType: "tun", Network: "udp"}
	trace := &dnsTrace{question: msg.Question[0]}
	ctx = context.WithValue(ctx, dnsTraceKey{}, trace)
	response, err := router.Exchange(adapter.WithContext(ctx, meta), msg, adapter.DNSQueryOptions{})
	a := domainAnswer{Type: dns.TypeToString[kind], State: "OK", Addresses: []string{}, Milliseconds: time.Since(start).Milliseconds()}
	trace.mu.Lock()
	a.Attempts = slices.Clone(trace.attempts)
	trace.mu.Unlock()
	if err != nil || response == nil {
		a.State = "查询失败"
		if ctx.Err() != nil {
			a.State = "超时"
		}
		return a
	}
	if response.Rcode != dns.RcodeSuccess {
		a.State = dns.RcodeToString[response.Rcode]
		if a.State == "" {
			a.State = "DNS 错误"
		}
		return a
	}
	for _, rr := range response.Answer {
		if rr.Header().Rrtype == kind && (a.TTL == nil || rr.Header().Ttl < *a.TTL) {
			ttl := rr.Header().Ttl
			a.TTL = &ttl
		}
		switch record := rr.(type) {
		case *dns.A:
			if kind == dns.TypeA {
				if ip, ok := netip.AddrFromSlice(record.A); ok {
					a.add(ip.Unmap())
				}
			}
		case *dns.AAAA:
			if kind == dns.TypeAAAA {
				if ip, ok := netip.AddrFromSlice(record.AAAA); ok {
					a.add(ip)
				}
			}
		}
	}
	if len(a.Addresses) == 0 {
		a.State = "无地址"
	}
	return a
}

// Bound the whole lookup, including a transport that has not returned on cancellation.
func lookupDomain(parent context.Context, router dnsExchanger, host string) []domainAnswer {
	ctx, cancel := context.WithTimeout(parent, 6*time.Second)
	defer cancel()
	answers := []domainAnswer{{Type: "A", State: "超时", Addresses: []string{}}, {Type: "AAAA", State: "超时", Addresses: []string{}}}
	replies := make(chan domainAnswer, 2)
	for _, kind := range []uint16{dns.TypeA, dns.TypeAAAA} {
		go func() { replies <- lookupType(ctx, router, host, kind) }()
	}
	for range 2 {
		select {
		case a := <-replies:
			if a.Type == "A" {
				answers[0] = a
			} else {
				answers[1] = a
			}
		case <-ctx.Done():
			return answers
		}
	}
	return answers
}

func (m *TunnelManager) diagnoseDomain(req OperationRequest) OperationResponse {
	target, isIP := diagnosticTarget(req.Target)
	req.Target = target
	if !validDomainRequest(req) || req.QuerySystem || req.Document != "" {
		return errResp("请检查域名或 IP、协议和端口")
	}
	m.mu.Lock()
	engine := m.engine
	m.mu.Unlock()
	if engine == nil || engine.box == nil || (!isIP && engine.dnsRouter == nil) {
		return errResp("当前内核不可用，请检查 Steer 连接")
	}
	var answers []domainAnswer
	if !isIP {
		answers = lookupDomain(engine.runContext, engine.dnsRouter, req.Target)
	}
	// A reload may replace the instance during a query. Pin its rule sets and
	// selection only during local matching, never while waiting on DNS.
	m.mu.Lock()
	defer m.mu.Unlock()
	if engine != m.engine {
		return errResp("查询期间内核已切换，请重新诊断")
	}
	source := domainSource{router: engine.box.Router(), outbounds: engine.box.Outbound()}
	return source.report(req, engine.configInput, answers)
}
