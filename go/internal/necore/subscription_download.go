// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"net"
	"net/http"
	"time"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/subscription"
	M "github.com/sagernet/sing/common/metadata"
)

// Select a transport for each feed, including redirects. Connections are never
// shared across feeds, even when two URLs use the same host and port.
func (m *TunnelManager) downloadClient(ctx context.Context, paths EnvironmentPaths, connected bool) subscription.DownloadClient {
	return func(saved model.Intent, sub model.Subscription) (*http.Client, error) {
		r, err := subscription.ResolveDownloadRoute(saved, sub)
		if err != nil {
			return nil, err
		}
		var transport *http.Transport
		switch {
		case !connected:
			if r.ID != "" && r.Kind != "direct" {
				return nil, subscription.ErrDownloadOffline
			}
			transport = &http.Transport{DisableKeepAlives: true}
		case r.ID == "":
			transport = m.subscriptionTransport(ctx, paths)
		default:
			transport = m.outboundTransport(ctx, paths, r)
		}
		if transport == nil {
			return nil, subscription.ErrDownloadRoute
		}
		return &http.Client{Timeout: 30 * time.Second, Transport: transport}, nil
	}
}

func (m *TunnelManager) outboundTransport(ctx context.Context, paths EnvironmentPaths, route model.Route) *http.Transport {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.engine == nil || m.engine.box == nil || m.paths.RunDirectory != paths.RunDirectory {
		return nil
	}
	// Check the running generation too. A pending edit may have reused an ID
	// for another type of outlet or another WireGuard tunnel.
	for _, active := range m.activeValue.Routes {
		if !active.Enabled || active.ID != route.ID || active.Kind != route.Kind || active.Tunnel != route.Tunnel {
			continue
		}
		out, ok := m.engine.box.Outbound().Outbound(compiler.RouteOutboundTag(route.ID))
		if !ok {
			return nil
		}
		return &http.Transport{DisableKeepAlives: true, DialContext: func(dialCtx context.Context, network, address string) (net.Conn, error) {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			dest := M.ParseSocksaddr(address)
			if !dest.IsValid() || dest.Port == 0 {
				return nil, subscription.ErrDownloadRoute
			}
			// Keep the hostname for sing-box's private DNS and HTTP's TLS/SNI.
			return out.DialContext(dialCtx, "tcp", dest)
		}}
	}
	return nil
}
