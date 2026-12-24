// SPDX-License-Identifier: GPL-3.0-or-later

// Package smartswitch evaluates physical-interface reachability probes and
// sandboxed Starlark scripts to drive sing-box selector outbounds without
// modifying upstream sing-box.
package smartswitch

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
	model "github.com/steer-org/steer/go/internal/intent"
)

const (
	defaultDNSTimeout    = 1000 * time.Millisecond
	defaultTCPTimeout    = 800 * time.Millisecond
	defaultHTTPTimeout   = 2000 * time.Millisecond
	maxRulesEvalDuration = 15 * time.Second
	maxHTTPBodyBytes     = 16 << 10
)

// WANInfo describes the current physical WAN interface and its assigned
// non-loopback IP addresses.
type WANInfo struct {
	Interface string   `json:"interface,omitempty"`
	IPs       []string `json:"ips,omitempty"`
	CIDRs     []string `json:"cidrs,omitempty"`
}

// Dialer abstracts physical-WAN direct dialing so probes never loop through
// the TUN device or WireGuard endpoints.
type Dialer interface {
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
	WANInfo() WANInfo
}

// loopbackAllowedDialer is an internal test hook allowing local loopback mock
// servers in unit tests without relaxing production loopback protection.
type loopbackAllowedDialer interface {
	allowLoopbackProbe() bool
}

func allowsLoopback(dialer Dialer) bool {
	if allowed, ok := dialer.(loopbackAllowedDialer); ok {
		return allowed.allowLoopbackProbe()
	}
	return false
}

// SystemDirectDialer dials directly bound to InterfaceName (via IP_BOUND_IF on
// Darwin) for offline dry-run probe testing outside the tunnel process.
type SystemDirectDialer struct {
	InterfaceName string
}

func (d SystemDirectDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	nd := &net.Dialer{
		Control: bindControlForInterface(d.InterfaceName, address),
	}
	return nd.DialContext(ctx, network, address)
}

func (d SystemDirectDialer) WANInfo() WANInfo {
	return ReadInterfaceWANInfo(d.InterfaceName)
}

// ReadInterfaceWANInfo reads non-loopback IPv4/IPv6 addresses for ifaceName.
// When ifaceName is empty, it picks the first running non-virtual physical interface.
func ReadInterfaceWANInfo(ifaceName string) WANInfo {
	ifaces, err := net.Interfaces()
	if err != nil {
		return WANInfo{Interface: ifaceName}
	}
	var chosen *net.Interface
	for i := range ifaces {
		iface := &ifaces[i]
		if ifaceName != "" {
			if iface.Name == ifaceName {
				chosen = iface
				break
			}
			continue
		}
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagRunning == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		if isVirtualInterfaceName(iface.Name) {
			continue
		}
		addrs, err := iface.Addrs()
		if err == nil && hasUsableAddr(addrs) {
			chosen = iface
			break
		}
	}
	if chosen == nil {
		return WANInfo{Interface: ifaceName}
	}
	addrs, err := chosen.Addrs()
	if err != nil {
		return WANInfo{Interface: chosen.Name}
	}
	info := WANInfo{Interface: chosen.Name}
	for _, raw := range addrs {
		ipNet, ok := raw.(*net.IPNet)
		if !ok || ipNet.IP == nil {
			continue
		}
		addr, ok := netip.AddrFromSlice(ipNet.IP)
		if !ok {
			continue
		}
		addr = addr.Unmap()
		if addr.IsLoopback() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() || addr.IsMulticast() {
			continue
		}
		ones, _ := ipNet.Mask.Size()
		prefix := netip.PrefixFrom(addr, ones).Masked()
		info.IPs = append(info.IPs, addr.String())
		info.CIDRs = append(info.CIDRs, prefix.String())
	}
	return info
}

func hasUsableAddr(addrs []net.Addr) bool {
	for _, raw := range addrs {
		ipNet, ok := raw.(*net.IPNet)
		if !ok || ipNet.IP == nil {
			continue
		}
		addr, ok := netip.AddrFromSlice(ipNet.IP)
		if !ok {
			continue
		}
		addr = addr.Unmap()
		if !addr.IsLoopback() && !addr.IsLinkLocalUnicast() && !addr.IsMulticast() {
			return true
		}
	}
	return false
}

func isVirtualInterfaceName(name string) bool {
	for _, prefix := range []string{"utun", "tun", "tap", "lo", "awdl", "llw", "p2p", "anpi", "bridge", "ap", "gif", "stf", "docker", "veth", "virbr", "wg"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

type DNSResult struct {
	OK        bool     `json:"ok"`
	Rcode     string   `json:"rcode,omitempty"`
	IPs       []string `json:"ips,omitempty"`
	Answers   []string `json:"answers,omitempty"`
	LatencyMS int      `json:"latency_ms,omitempty"`
	Error     string   `json:"error,omitempty"`
}

type TCPResult struct {
	OK        bool   `json:"ok"`
	LatencyMS int    `json:"latency_ms,omitempty"`
	Error     string `json:"error,omitempty"`
}

type HTTPResult struct {
	OK         bool              `json:"ok"`
	Status     int               `json:"status,omitempty"`
	Headers    map[string]string `json:"headers,omitempty"`
	CertSHA256 string            `json:"cert_sha256,omitempty"`
	Body       string            `json:"body,omitempty"`
	LatencyMS  int               `json:"latency_ms,omitempty"`
	Error      string            `json:"error,omitempty"`
}

type EvalResult struct {
	Target       string `json:"target"`
	MatchedRule  string `json:"matched_rule,omitempty"`
	Detail       string `json:"detail,omitempty"`
	Error        string `json:"error,omitempty"`
	UsedFallback bool   `json:"used_fallback,omitempty"`
	LatencyMS    int    `json:"latency_ms,omitempty"`
}

func clampTimeout(timeout time.Duration, fallback time.Duration) time.Duration {
	if timeout <= 0 {
		timeout = fallback
	}
	if timeout < 100*time.Millisecond {
		timeout = 100 * time.Millisecond
	}
	if timeout > 10*time.Second {
		timeout = 10 * time.Second
	}
	return timeout
}

func validateTargetIP(rawHost string, dialer Dialer) (netip.Addr, error) {
	host := strings.Trim(strings.TrimSpace(rawHost), "[]")
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return netip.Addr{}, errors.New("探针目标必须使用 IP 地址，避免 DNS 路由循环依赖")
	}
	addr = addr.Unmap()
	if model.IsDisallowedProbeAddr(addr) {
		if addr.IsLoopback() && allowsLoopback(dialer) {
			return addr, nil
		}
		return netip.Addr{}, errors.New("探针目标不能使用回环、未指定或组播地址")
	}
	return addr, nil
}

func normalizeServerPort(server string, port int, defaultPort int, dialer Dialer) (string, error) {
	trimmed := strings.TrimSpace(server)
	if trimmed == "" {
		return "", errors.New("server is empty")
	}
	host := trimmed
	portNum := port
	if portNum <= 0 {
		if h, p, err := net.SplitHostPort(trimmed); err == nil && h != "" && p != "" {
			parsedPort, convErr := strconv.Atoi(p)
			if convErr != nil || parsedPort < 1 || parsedPort > 65535 {
				return "", fmt.Errorf("invalid port %q", p)
			}
			host = h
			portNum = parsedPort
		} else {
			portNum = defaultPort
		}
	}
	if portNum < 1 || portNum > 65535 {
		return "", errors.New("port must be 1..65535")
	}
	addr, err := validateTargetIP(host, dialer)
	if err != nil {
		return "", err
	}
	return net.JoinHostPort(addr.String(), strconv.Itoa(portNum)), nil
}

// ProbeDNS sends a single DNS query directly through dialer (UDP with TCP
// fallback on truncation).
func ProbeDNS(ctx context.Context, dialer Dialer, server string, port int, domain, qtype string, timeout time.Duration) DNSResult {
	start := time.Now()
	addr, err := normalizeServerPort(server, port, 53, dialer)
	if err != nil {
		return DNSResult{Error: err.Error()}
	}
	qname := strings.TrimSpace(domain)
	if qname == "" {
		return DNSResult{Error: "domain is empty"}
	}
	dnsType := dns.TypeA
	normQType := strings.ToUpper(strings.TrimSpace(qtype))
	switch normQType {
	case "", "A":
		normQType = "A"
		dnsType = dns.TypeA
	case "AAAA":
		dnsType = dns.TypeAAAA
	case "TXT":
		dnsType = dns.TypeTXT
	default:
		return DNSResult{Error: "unsupported qtype: " + qtype}
	}

	msg := new(dns.Msg)
	msg.SetQuestion(dns.Fqdn(qname), dnsType)
	msg.RecursionDesired = true

	pctx, cancel := context.WithTimeout(ctx, clampTimeout(timeout, defaultDNSTimeout))
	defer cancel()

	resp, err := exchangeDNS(pctx, dialer, "udp", addr, msg)
	if err == nil && resp != nil && resp.Truncated {
		if tcpResp, tcpErr := exchangeDNS(pctx, dialer, "tcp", addr, msg); tcpErr == nil && tcpResp != nil {
			resp = tcpResp
		}
	}
	elapsed := int(time.Since(start).Milliseconds())
	if err != nil {
		return DNSResult{LatencyMS: elapsed, Error: err.Error()}
	}
	if resp == nil {
		return DNSResult{LatencyMS: elapsed, Error: "empty DNS response"}
	}

	rcode := dns.RcodeToString[resp.Rcode]
	if rcode == "" {
		rcode = strconv.Itoa(resp.Rcode)
	}
	var ips []string
	var texts []string
	var answers []string
	for _, rr := range resp.Answer {
		switch typed := rr.(type) {
		case *dns.A:
			if typed.A != nil {
				s := typed.A.String()
				ips = append(ips, s)
				answers = append(answers, s)
			}
		case *dns.AAAA:
			if typed.AAAA != nil {
				s := typed.AAAA.String()
				ips = append(ips, s)
				answers = append(answers, s)
			}
		case *dns.TXT:
			joined := strings.Join(typed.Txt, "")
			texts = append(texts, joined)
			answers = append(answers, joined)
		case *dns.CNAME:
			answers = append(answers, strings.TrimSuffix(typed.Target, "."))
		}
	}
	// Require concrete matching records (not just a dangling CNAME).
	ok := false
	if resp.Rcode == dns.RcodeSuccess {
		if normQType == "TXT" {
			ok = len(texts) > 0
		} else {
			ok = len(ips) > 0
		}
	}
	return DNSResult{
		OK:        ok,
		Rcode:     rcode,
		IPs:       ips,
		Answers:   answers,
		LatencyMS: elapsed,
	}
}

func exchangeDNS(ctx context.Context, dialer Dialer, network, addr string, msg *dns.Msg) (*dns.Msg, error) {
	wire, err := msg.Pack()
	if err != nil {
		return nil, err
	}
	conn, err := dialer.DialContext(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	done := make(chan struct{})
	defer func() {
		close(done)
		_ = conn.Close()
	}()
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.SetDeadline(time.Now())
			_ = conn.Close()
		case <-done:
		}
	}()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	var resp *dns.Msg
	if network == "tcp" {
		framed := make([]byte, 2+len(wire))
		binary.BigEndian.PutUint16(framed[:2], uint16(len(wire)))
		copy(framed[2:], wire)
		if _, err := conn.Write(framed); err != nil {
			return nil, err
		}
		var lenBuf [2]byte
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return nil, err
		}
		respLen := int(binary.BigEndian.Uint16(lenBuf[:]))
		if respLen == 0 || respLen > 65535 {
			return nil, fmt.Errorf("invalid DNS TCP response length %d", respLen)
		}
		respBuf := make([]byte, respLen)
		if _, err := io.ReadFull(conn, respBuf); err != nil {
			return nil, err
		}
		resp = new(dns.Msg)
		if err := resp.Unpack(respBuf); err != nil {
			return nil, err
		}
	} else {
		if _, err := conn.Write(wire); err != nil {
			return nil, err
		}
		buf := make([]byte, 4096)
		n, err := conn.Read(buf)
		if err != nil {
			return nil, err
		}
		resp = new(dns.Msg)
		if err := resp.Unpack(buf[:n]); err != nil {
			return nil, err
		}
	}
	if resp.Id != msg.Id {
		return nil, errors.New("DNS response transaction ID mismatch")
	}
	if len(resp.Question) > 0 && len(msg.Question) > 0 && !strings.EqualFold(resp.Question[0].Name, msg.Question[0].Name) {
		return nil, errors.New("DNS response question mismatch")
	}
	return resp, nil
}

// ProbeTCP checks whether a TCP handshake succeeds directly through dialer.
func ProbeTCP(ctx context.Context, dialer Dialer, host string, port int, timeout time.Duration) TCPResult {
	start := time.Now()
	addr, err := normalizeServerPort(host, port, 0, dialer)
	if err != nil {
		return TCPResult{Error: err.Error()}
	}
	pctx, cancel := context.WithTimeout(ctx, clampTimeout(timeout, defaultTCPTimeout))
	defer cancel()
	conn, err := dialer.DialContext(pctx, "tcp", addr)
	elapsed := int(time.Since(start).Milliseconds())
	if err != nil {
		return TCPResult{LatencyMS: elapsed, Error: err.Error()}
	}
	_ = conn.Close()
	return TCPResult{OK: true, LatencyMS: elapsed}
}

// ProbeHTTP performs a single direct HTTP(S) GET request through dialer without
// using any proxy or following redirects.
func ProbeHTTP(ctx context.Context, dialer Dialer, rawURL string, tlsSHA256 string, insecure bool, timeout time.Duration) HTTPResult {
	start := time.Now()
	target := strings.TrimSpace(rawURL)
	if target == "" {
		return HTTPResult{Error: "url is empty"}
	}
	parsed, parseErr := url.Parse(target)
	if parseErr != nil || parsed == nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Hostname() == "" {
		return HTTPResult{Error: "HTTP 探针必须填写有效的 http:// 或 https:// 地址"}
	}
	if _, err := validateTargetIP(parsed.Hostname(), dialer); err != nil {
		return HTTPResult{Error: err.Error()}
	}

	expectedFP := model.NormalizeFingerprint(tlsSHA256)
	var fpMu sync.Mutex
	var leafFP string
	setLeafFP := func(fp string) {
		fpMu.Lock()
		leafFP = fp
		fpMu.Unlock()
	}
	getLeafFP := func() string {
		fpMu.Lock()
		defer fpMu.Unlock()
		return leafFP
	}

	tlsCfg := &tls.Config{
		MinVersion:         tls.VersionTLS12,
		InsecureSkipVerify: insecure || expectedFP != "",
		VerifyConnection: func(cs tls.ConnectionState) error {
			fp := ""
			if len(cs.PeerCertificates) > 0 {
				sum := sha256.Sum256(cs.PeerCertificates[0].Raw)
				fp = hex.EncodeToString(sum[:])
				setLeafFP(fp)
			}
			if expectedFP != "" && fp != expectedFP {
				return fmt.Errorf("TLS 证书指纹不匹配（收到 %s）", fp)
			}
			return nil
		},
	}

	transport := &http.Transport{
		Proxy:             nil,
		DialContext:       dialer.DialContext,
		TLSClientConfig:   tlsCfg,
		DisableKeepAlives: true,
		ForceAttemptHTTP2: false,
	}
	defer transport.CloseIdleConnections()

	wait := clampTimeout(timeout, defaultHTTPTimeout)
	pctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()

	req, err := http.NewRequestWithContext(pctx, http.MethodGet, target, nil)
	if err != nil {
		return HTTPResult{Error: err.Error()}
	}
	req.Header.Set("User-Agent", "Steer-Probe/1")

	client := &http.Client{
		Transport: transport,
		Timeout:   wait,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := client.Do(req)
	elapsed := int(time.Since(start).Milliseconds())
	if err != nil {
		return HTTPResult{CertSHA256: getLeafFP(), LatencyMS: elapsed, Error: err.Error()}
	}
	defer resp.Body.Close()

	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, maxHTTPBodyBytes))
	headers := make(map[string]string, len(resp.Header))
	for k, vals := range resp.Header {
		if len(vals) > 0 {
			headers[strings.ToLower(k)] = vals[0]
		}
	}
	fp := getLeafFP()
	if resp.TLS != nil && fp == "" && len(resp.TLS.PeerCertificates) > 0 {
		sum := sha256.Sum256(resp.TLS.PeerCertificates[0].Raw)
		fp = hex.EncodeToString(sum[:])
	}
	return HTTPResult{
		OK:         resp.StatusCode >= 200 && resp.StatusCode < 400,
		Status:     resp.StatusCode,
		Headers:    headers,
		CertSHA256: fp,
		Body:       string(bodyBytes),
		LatencyMS:  elapsed,
	}
}

// ProbeSubnet checks whether any current physical WAN IP belongs to at least
// one of the configured CIDR prefixes.
func ProbeSubnet(wan WANInfo, cidrs []string) bool {
	prefixes := make([]netip.Prefix, 0, len(cidrs))
	for _, raw := range cidrs {
		if p, err := netip.ParsePrefix(strings.TrimSpace(raw)); err == nil {
			prefixes = append(prefixes, p)
		}
	}
	if len(prefixes) == 0 {
		return false
	}
	for _, rawIP := range wan.IPs {
		addr, err := netip.ParseAddr(strings.TrimSpace(rawIP))
		if err != nil {
			continue
		}
		addr = addr.Unmap()
		for _, p := range prefixes {
			if p.Contains(addr) {
				return true
			}
		}
	}
	return false
}

func ipsMatchExpected(ips, expected []string) bool {
	if len(expected) == 0 {
		return true
	}
	for _, rawIP := range ips {
		addr, err := netip.ParseAddr(strings.TrimSpace(rawIP))
		if err != nil {
			continue
		}
		addr = addr.Unmap()
		for _, rawExp := range expected {
			trimmed := strings.TrimSpace(rawExp)
			if expAddr, err := netip.ParseAddr(trimmed); err == nil {
				if addr == expAddr.Unmap() {
					return true
				}
				continue
			}
			if expPrefix, err := netip.ParsePrefix(trimmed); err == nil {
				if expPrefix.Contains(addr) {
					return true
				}
			}
		}
	}
	return false
}

func textMatchesExpected(answers, expected []string) bool {
	if len(expected) == 0 {
		return true
	}
	for _, ans := range answers {
		for _, exp := range expected {
			if strings.Contains(ans, strings.TrimSpace(exp)) {
				return true
			}
		}
	}
	return false
}

func evaluateProbe(ctx context.Context, dialer Dialer, probe model.SelectorAutoProbe) (bool, string) {
	timeout := time.Duration(probe.TimeoutMS) * time.Millisecond
	matched := false
	detail := ""
	switch probe.Kind {
	case "dns":
		res := ProbeDNS(ctx, dialer, probe.Server, probe.Port, probe.Domain, probe.QType, timeout)
		if strings.EqualFold(strings.TrimSpace(probe.QType), "TXT") {
			matched = res.OK && textMatchesExpected(res.Answers, probe.ExpectText)
		} else {
			matched = res.OK && ipsMatchExpected(res.IPs, probe.ExpectIPs)
		}
		if res.Error != "" {
			detail = fmt.Sprintf("DNS %s 失败: %s", probe.Server, res.Error)
		} else if len(res.Answers) > 0 {
			detail = fmt.Sprintf("DNS %s → %s (%dms)", probe.Domain, strings.Join(res.Answers, ","), res.LatencyMS)
		} else {
			detail = fmt.Sprintf("DNS %s → %s (%dms)", probe.Domain, res.Rcode, res.LatencyMS)
		}
	case "tcp":
		res := ProbeTCP(ctx, dialer, probe.Server, probe.Port, timeout)
		matched = res.OK
		if res.OK {
			detail = fmt.Sprintf("TCP %s:%d 可达 (%dms)", probe.Server, probe.Port, res.LatencyMS)
		} else if res.Error != "" {
			detail = fmt.Sprintf("TCP %s:%d 不可达: %s", probe.Server, probe.Port, res.Error)
		} else {
			detail = fmt.Sprintf("TCP %s:%d 不可达", probe.Server, probe.Port)
		}
	case "http":
		res := ProbeHTTP(ctx, dialer, probe.URL, probe.TLSSHA256, probe.Insecure, timeout)
		if res.Error == "" {
			if len(probe.ExpectStatus) > 0 {
				matched = slices.Contains(probe.ExpectStatus, res.Status)
			} else {
				matched = res.OK
			}
			detail = fmt.Sprintf("HTTP %d (%dms)", res.Status, res.LatencyMS)
		} else {
			detail = fmt.Sprintf("HTTP 失败: %s", res.Error)
		}
	case "subnet":
		wan := dialer.WANInfo()
		matched = ProbeSubnet(wan, probe.CIDRs)
		if len(wan.IPs) > 0 {
			detail = fmt.Sprintf("物理网卡 %s (%s)", wan.Interface, strings.Join(wan.IPs, ","))
		} else {
			detail = "未检测到物理网卡地址"
		}
	}
	if probe.Negate {
		matched = !matched
		detail = "非(" + detail + ")"
	}
	return matched, detail
}

// EvaluateRules evaluates ordered declarative rules under a bounded total
// deadline and returns the first matching target or cfg.Fallback.
func EvaluateRules(parent context.Context, dialer Dialer, cfg model.SelectorAuto) EvalResult {
	start := time.Now()
	ctx, cancel := context.WithTimeout(parent, maxRulesEvalDuration)
	defer cancel()

	var notes []string
	for i, rule := range cfg.Rules {
		if ctx.Err() != nil {
			return EvalResult{
				Target:       cfg.Fallback,
				Detail:       "规则探测达到总时长上限，使用兜底出口",
				Error:        ctx.Err().Error(),
				UsedFallback: true,
				LatencyMS:    int(time.Since(start).Milliseconds()),
			}
		}
		allMatch := len(rule.Probes) > 0
		var ruleNotes []string
		for _, probe := range rule.Probes {
			if ctx.Err() != nil {
				allMatch = false
				break
			}
			ok, note := evaluateProbe(ctx, dialer, probe)
			ruleNotes = append(ruleNotes, note)
			if !ok {
				allMatch = false
				break
			}
		}
		if allMatch {
			name := strings.TrimSpace(rule.Name)
			if name == "" {
				name = fmt.Sprintf("分支 %d", i+1)
			}
			return EvalResult{
				Target:      rule.Target,
				MatchedRule: name,
				Detail:      strings.Join(ruleNotes, "；"),
				LatencyMS:   int(time.Since(start).Milliseconds()),
			}
		}
		if len(ruleNotes) > 0 {
			notes = append(notes, ruleNotes[len(ruleNotes)-1])
		}
	}
	detail := "未命中探针，使用兜底出口"
	if len(notes) > 0 {
		detail = "未命中（" + strings.Join(notes, " / ") + "）"
	}
	return EvalResult{
		Target:       cfg.Fallback,
		Detail:       detail,
		UsedFallback: true,
		LatencyMS:    int(time.Since(start).Milliseconds()),
	}
}

// Evaluate executes either declarative rules or a sandboxed Starlark script.
func Evaluate(ctx context.Context, dialer Dialer, members []string, cfg model.SelectorAuto) EvalResult {
	if cfg.Mode == "script" {
		return EvaluateScript(ctx, dialer, members, cfg)
	}
	return EvaluateRules(ctx, dialer, cfg)
}
