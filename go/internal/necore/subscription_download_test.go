// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/subscription"
)

func TestDownloadClientDoesNotFallBack(t *testing.T) {
	m := NewTunnelManager()
	paths := EnvironmentPaths{RunDirectory: t.TempDir()}
	saved := model.Intent{Routes: []model.Route{{ID: "d", Kind: "direct", Enabled: true}, {ID: "p", Kind: "single", Enabled: true}, {ID: "w", Kind: "wireguard", Enabled: true, Tunnel: "wg"}}, WireGuardTunnels: []model.WireGuardTunnel{{ID: "wg", Enabled: true, Peers: []model.WireGuardPeer{{AllowedIPs: []string{"10.8.0.0/24"}}}}}}
	sub := model.Subscription{URL: "https://private.example/test", DNSHosts: map[string][]string{"private.example": {"10.8.0.3"}}}
	offline := m.downloadClient(context.Background(), paths, false)
	for _, id := range []string{"", "w", "p"} {
		sub.DownloadRoute = id
		if c, err := offline(saved, sub); !errors.Is(err, subscription.ErrDownloadOffline) || c != nil {
			t.Fatal("offline update bypassed the selected outlet")
		}
		if c, err := m.downloadClient(context.Background(), paths, true)(saved, sub); !errors.Is(err, subscription.ErrDownloadRoute) || c != nil {
			t.Fatal("no engine but download proceeded")
		}
	}
	sub.DownloadRoute = "d"
	if c, err := offline(saved, sub); err != nil || c == nil {
		t.Fatal("offline direct download was blocked")
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) }))
	defer server.Close()
	engine, err := startSingBoxEngine([]byte(`{"log":{"disabled":true},"outbounds":[{"type":"direct","tag":"steer-route-d"}],"route":{"rules":[{"action":"reject"}]}}`), paths.RunDirectory, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	m.engine = engine
	m.paths = paths
	m.activeValue = saved
	sub.URL = server.URL
	live := m.downloadClient(context.Background(), paths, true)
	c, err := live(saved, sub)
	if err != nil {
		t.Fatal(err)
	}
	res, err := c.Get(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != 204 {
		t.Fatal("explicit direct was not used")
	}
	sub.DownloadRoute = ""
	c, err = live(saved, sub)
	if err != nil {
		t.Fatal(err)
	}
	if res, err = c.Get(server.URL); err == nil {
		res.Body.Close()
		t.Fatal("automatic mode ignored reject rule")
	}
	sub.DownloadRoute = "w"
	if _, err = live(saved, sub); err == nil {
		t.Fatal("missing live outlet accepted")
	}
}
