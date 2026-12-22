// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/miekg/dns"
)

// Read just the saved resolver settings. This operation runs in the app and
// must not start the tunnel, load subscriptions or initialize a missing config.
type nodeDNS struct {
	Routes    []model.Route      `json:"routes"`
	Bootstrap model.Bootstrap    `json:"bootstrap"`
	Profiles  []model.DNSProfile `json:"dns_profiles"`
}

func resolveNode(parent context.Context, path, raw string) OperationResponse {
	host := diagnosticHost(raw)
	if host == "" || localNodeName(host) {
		return errResp("节点域名不可用于地区查询")
	}
	var config nodeDNS
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &config) != nil {
		return errResp("无法读取引导 DNS")
	}
	b := config.Bootstrap
	if _, err := netip.ParseAddr(b.Server); err != nil || b.ServerPort < 1 || b.ServerPort > 65535 ||
		(b.Protocol != "udp" && b.Protocol != "tcp") {
		return errResp("无效的引导 DNS")
	}
	ctx, cancel := context.WithTimeout(parent, 6*time.Second)
	defer cancel()
	target := net.JoinHostPort(b.Server, strconv.Itoa(b.ServerPort))
	resolver := net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
		if b.Protocol == "tcp" {
			network = "tcp"
		}
		return (&net.Dialer{}).DialContext(ctx, network, target)
	}}
	network := "ip"
	switch b.Strategy {
	case "ipv4_only":
		network = "ip4"
	case "ipv6_only":
		network = "ip6"
	}
	lookup, stop := context.WithTimeout(ctx, 3*time.Second)
	ips, _ := resolver.LookupNetIP(lookup, network, host+".")
	stop()
	answer, retry := nodeAddresses(ips, b.Strategy)
	if retry && config.canRetryHTTPS() && ctx.Err() == nil {
		answer, _ = nodeAddresses(nodeHTTPSLookup(ctx, host, b.Server, network), b.Strategy)
	}
	return okPayload(answer)
}

func localNodeName(host string) bool {
	for _, suffix := range []string{"localhost", "local", "lan", "internal", "onion", "invalid", "arpa"} {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

// Retry only synthetic responses, never NXDOMAIN, private names, or timeouts.
// Require the same IP, a verified certificate, a direct route and standard path.
func (c nodeDNS) canRetryHTTPS() bool {
	// An empty query_route follows business traffic and is not explicit
	// permission to send node names over a direct HTTPS connection.
	direct := map[string]bool{}
	for _, r := range c.Routes {
		if r.ID != "" && r.Enabled && r.Kind == "direct" {
			direct[r.ID] = true
		}
	}
	for _, p := range c.Profiles {
		if p.Enabled && p.Protocol == "https" && p.Server == c.Bootstrap.Server &&
			p.ServerPort == 443 && !p.Insecure && direct[p.QueryRoute] &&
			(p.Path == "" || p.Path == "/dns-query") &&
			(p.TLSServerName == "" || p.TLSServerName == p.Server) {
			return true
		}
	}
	return false
}

var nodeFakePool = netip.MustParsePrefix("198.18.0.0/15")

func nodeAddresses(ips []netip.Addr, strategy string) (domainAnswer, bool) {
	a := domainAnswer{Type: "bootstrap", State: "OK", Addresses: []string{}}
	var other []netip.Addr
	var fake bool
	for _, ip := range ips {
		ip = ip.Unmap()
		if !geographicIP(ip.String()).IsValid() {
			fake = fake || nodeFakePool.Contains(ip)
			continue
		}
		if strategy == "prefer_ipv4" && ip.Is6() || strategy == "prefer_ipv6" && ip.Is4() {
			other = append(other, ip)
		} else {
			a.add(ip)
		}
	}
	for _, ip := range other {
		a.add(ip)
	}
	if len(a.Addresses) == 0 {
		a.State = "无可定位地址"
	}
	return a, fake && len(a.Addresses) == 0
}

var nodeHTTPSClient = &http.Client{
	Transport:     &http.Transport{ForceAttemptHTTP2: true, IdleConnTimeout: 30 * time.Second},
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func nodeHTTPSLookup(ctx context.Context, host, server, network string) []netip.Addr {
	url := "https://" + net.JoinHostPort(server, "443") + "/dns-query"
	kinds := []uint16{dns.TypeA, dns.TypeAAAA}
	if network == "ip4" {
		kinds = kinds[:1]
	} else if network == "ip6" {
		kinds = kinds[1:]
	}
	results := make(chan []netip.Addr, len(kinds))
	for _, kind := range kinds {
		go func() { results <- nodeHTTPSQuery(ctx, url, host, kind) }()
	}
	var ips []netip.Addr
	for range kinds {
		ips = append(ips, (<-results)...)
	}
	return ips
}

func nodeHTTPSQuery(ctx context.Context, url, host string, kind uint16) []netip.Addr {
	q := new(dns.Msg).SetQuestion(dns.Fqdn(host), kind)
	q.Id = 0
	wire, err := q.Pack()
	if err != nil {
		return nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(wire))
	if err != nil {
		return nil
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	res, err := nodeHTTPSClient.Do(req)
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK || res.Header.Get("Content-Type") != "application/dns-message" {
		return nil
	}
	var answer dns.Msg
	raw, err := io.ReadAll(io.LimitReader(res.Body, 65536))
	if err != nil || len(raw) > 65535 || answer.Unpack(raw) != nil || !answer.Response ||
		answer.Id != q.Id || answer.Truncated || answer.Rcode != dns.RcodeSuccess ||
		len(answer.Question) != 1 || answer.Question[0] != q.Question[0] {
		return nil
	}
	var ips []netip.Addr
	name := q.Question[0].Name
	for _, rr := range answer.Answer {
		if !strings.EqualFold(rr.Header().Name, name) || rr.Header().Class != dns.ClassINET {
			continue
		}
		switch r := rr.(type) {
		case *dns.CNAME:
			name = r.Target
		case *dns.A:
			if ip, ok := netip.AddrFromSlice(r.A); ok && kind == dns.TypeA {
				ips = append(ips, ip.Unmap())
			}
		case *dns.AAAA:
			if ip, ok := netip.AddrFromSlice(r.AAAA); ok && kind == dns.TypeAAAA {
				ips = append(ips, ip)
			}
		}
	}
	return ips
}
