// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

const maxTunnelSample = 4 << 20

func tunnelProbeTarget(raw string, download bool, value model.Intent, tunnelID string) bool {
	u, err := url.Parse(raw)
	if err != nil || len(raw) > 2048 || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || strings.ContainsAny(raw, "?#\\") || (download && (u.Path == "" || u.Path == "/")) {
		return false
	}
	for _, sub := range value.Subscriptions {
		if original, err := url.Parse(sub.URL); err == nil && strings.EqualFold(original.Hostname(), u.Hostname()) && original.Path == u.Path && len(u.Path) > 1 {
			return false
		}
	}
	for _, tunnel := range value.WireGuardTunnels {
		if !tunnel.Enabled || tunnel.ID != tunnelID {
			continue
		}
		// Hostnames go to the live endpoint's own DNS. The WireGuard peer
		// enforces allowed_ips on every resolved IP, including IPv6.
		ip, err := netip.ParseAddr(u.Hostname())
		if err != nil {
			return true
		}
		for _, peer := range tunnel.Peers {
			for _, rawPrefix := range peer.AllowedIPs {
				if prefix, err := netip.ParsePrefix(rawPrefix); err == nil && prefix.Contains(ip.Unmap()) {
					return true
				}
			}
		}
	}
	return false
}

// Only the currently running endpoint can perform these probes. Never create
// a second peer, use a selector's current choice, or retry via the host.
func (m *TunnelManager) tunnelProbeTransport(ctx context.Context, req OperationRequest) *http.Transport {
	m.mu.Lock()
	value, paths := m.activeValue, m.paths
	m.mu.Unlock()
	if req.ID == "" || req.RouteID == "" || !tunnelProbeTarget(req.Target, req.Download, value, req.ID) {
		return nil
	}
	for _, r := range value.Routes {
		if r.Enabled && r.Kind == "wireguard" && r.ID == req.RouteID && r.Tunnel == req.ID {
			return m.outboundTransport(ctx, paths, r)
		}
	}
	return nil
}

func (m *TunnelManager) probeTunnel(req OperationRequest) OperationResponse {
	timeout := 9 * time.Second
	if req.Download {
		timeout = 20 * time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return measureTunnel(ctx, m.tunnelProbeTransport(ctx, req), req)
}

func measureTunnel(ctx context.Context, transport *http.Transport, req OperationRequest) OperationResponse {
	if transport == nil || transport.DialContext == nil {
		return errResp("请检查隧道连接、测试地址和允许的网段")
	}
	defer transport.CloseIdleConnections()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, req.Target, nil)
	if err != nil {
		return errResp("测试地址不可用")
	}
	request.Header.Set("Accept-Encoding", "identity")
	request.Header.Set("Cache-Control", "no-cache")
	if req.Download {
		request.Header.Set("Range", "bytes=0-4194303")
	}
	start := time.Now()
	// A single round trip never follows redirects or consults the system proxy.
	res, err := transport.RoundTrip(request)
	if err != nil {
		return errResp("隧道内未收到 HTTPS 响应，请检查目标、证书与允许的网段")
	}
	defer res.Body.Close()
	elapsed := time.Since(start)
	if !req.Download {
		// Any authenticated HTTPS response proves connectivity, even a login redirect.
		return okPayload(map[string]int64{"milliseconds": max(int64(1), elapsed.Milliseconds())})
	}
	if res.StatusCode != http.StatusOK && res.StatusCode != http.StatusPartialContent {
		return errResp("请使用无需登录、不会跳转的文件直链")
	}
	start = time.Now()
	n, err := io.Copy(io.Discard, io.LimitReader(res.Body, maxTunnelSample))
	elapsed = time.Since(start)
	if err != nil {
		return errResp("下载中断或超时，请重试")
	}
	if n < 64<<10 || elapsed <= 0 {
		return errResp("文件太小，请使用至少 64 KiB 的文件")
	}
	return okPayload(map[string]int64{"bytes_per_second": int64(float64(n) / elapsed.Seconds()), "bytes": n})
}
