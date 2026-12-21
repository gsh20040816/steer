// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	C "github.com/sagernet/sing-box/constant"
	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/service"
)

// Keep the normal registry and transports (including the build-tagged QUIC
// implementations). Decorate only compiled Steer paths, not local or bootstrap.
func registerDNSPaths(r *boxdns.TransportRegistry) {
	base := include.DNSTransportRegistry()
	for _, kind := range []string{C.DNSTypeUDP, C.DNSTypeTCP} {
		installDNSPath(r, base, kind, func(o option.RemoteDNSServerOptions) string { return o.Detour })
	}
	for _, kind := range []string{C.DNSTypeTLS, C.DNSTypeQUIC} {
		installDNSPath(r, base, kind, func(o option.RemoteTLSDNSServerOptions) string { return o.Detour })
	}
	for _, kind := range []string{C.DNSTypeHTTPS, C.DNSTypeHTTP3} {
		installDNSPath(r, base, kind, func(o option.RemoteHTTPSDNSServerOptions) string { return o.Detour })
	}
}

func installDNSPath[T any](r, base *boxdns.TransportRegistry, kind string, exit func(T) string) {
	if _, ok := base.CreateOptions(kind); !ok {
		return
	}
	boxdns.RegisterTransport(r, kind, func(ctx context.Context, l log.ContextLogger, tag string, o T) (adapter.DNSTransport, error) {
		var t adapter.DNSTransport
		var err error
		// Explicit groups control every fallback themselves, even for AliDNS.
		if https, ok := any(o).(option.RemoteHTTPSDNSServerOptions); ok && kind == C.DNSTypeHTTPS && !strings.Contains(tag, "-pool-") {
			t, err = newResilientHTTPS(ctx, l, tag, https)
		} else {
			t, err = base.CreateDNSTransport(ctx, l, tag, kind, &o)
		}
		if err != nil || !strings.HasPrefix(tag, "steer-dns-") || !strings.Contains(tag, "-via-") {
			return t, err
		}
		network := "tcp"
		if kind == C.DNSTypeUDP || kind == C.DNSTypeQUIC || kind == C.DNSTypeHTTP3 {
			network = "udp"
		}
		return &pathTransport{DNSTransport: t, manager: service.FromContext[adapter.OutboundManager](ctx), detour: exit(o), network: network}, nil
	})
}

// sing-box includes Environment in both its in-memory and persistent cache
// keys, and rechecks it after the exchange, before committing the answer.
type pathTransport struct {
	adapter.DNSTransport
	manager         adapter.OutboundManager
	detour, network string
	mu              sync.Mutex
	last            string
}

func (p *pathTransport) Environment() []string {
	if p.detour == "" || p.manager == nil {
		return nil
	}
	tags := []string{p.detour}
	ob, _ := p.manager.Outbound(p.detour)
	for ob != nil && len(tags) < 24 {
		if group, ok := ob.(adapter.OutboundGroup); ok {
			ob = group.Selected(p.network)
		} else if dependencies := ob.Dependencies(); len(dependencies) == 1 {
			// A node can itself be reached through another selector.
			ob, _ = p.manager.Outbound(dependencies[0])
		} else {
			break
		}
		if ob == nil {
			break
		}
		tags = append(tags, ob.Tag())
	}
	return tags
}

func (p *pathTransport) SetKeepIdleConnections(keep bool) {
	if t, ok := p.DNSTransport.(adapter.IdleConnectionKeeper); ok {
		t.SetKeepIdleConnections(keep)
	}
}

func (p *pathTransport) CloseIdleConnections() {
	if t, ok := p.DNSTransport.(adapter.IdleConnectionKeeper); ok {
		t.CloseIdleConnections()
	}
}

func (p *pathTransport) begin(ctx context.Context, q *dns.Msg) func(*dns.Msg, error) {
	if p.detour != "" {
		key := strings.Join(p.Environment(), "/")
		p.mu.Lock()
		changed := p.last != "" && key != p.last
		p.last = key
		// Do not reuse an HTTP/2 or UDP connection established through the old exit.
		if changed {
			p.Reset()
		}
		p.mu.Unlock()
	}
	trace, _ := ctx.Value(dnsTraceKey{}).(*dnsTrace)
	if trace == nil || len(q.Question) != 1 || q.Question[0] != trace.question {
		return nil
	}
	start := time.Now()
	trace.mu.Lock()
	i := len(trace.attempts)
	trace.attempts = append(trace.attempts, dnsAttempt{Server: p.Tag(), State: "尚未完成"})
	trace.mu.Unlock()
	return func(m *dns.Msg, err error) {
		state := "查询失败"
		if err == nil && m != nil {
			state = dns.RcodeToString[m.Rcode]
		} else if ctx.Err() == context.Canceled {
			state = "已取消"
		} else if ctx.Err() == context.DeadlineExceeded {
			state = "超时"
		}
		trace.mu.Lock()
		trace.attempts[i].State = state
		trace.attempts[i].Milliseconds = time.Since(start).Milliseconds()
		trace.mu.Unlock()
	}
}

func (p *pathTransport) Exchange(ctx context.Context, q *dns.Msg) (*dns.Msg, error) {
	done := p.begin(ctx, q)
	m, err := p.DNSTransport.Exchange(ctx, q)
	if done != nil {
		done(m, err)
	}
	return m, err
}

func (p *pathTransport) ExchangeAsync(ctx context.Context, q *dns.Msg, callback func(*dns.Msg, error)) {
	if done := p.begin(ctx, q); done != nil {
		p.DNSTransport.ExchangeAsync(ctx, q, func(m *dns.Msg, err error) { done(m, err); callback(m, err) })
	} else {
		p.DNSTransport.ExchangeAsync(ctx, q, callback)
	}
}

type dnsAttempt struct {
	Server       string `json:"server"`
	State        string `json:"state"`
	Milliseconds int64  `json:"milliseconds"`
}
type dnsTraceKey struct{}
type dnsTrace struct {
	mu       sync.Mutex
	question dns.Question
	attempts []dnsAttempt
}
