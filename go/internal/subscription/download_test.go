// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestSubscriptionDownloadChoice(t *testing.T) {
	s := model.Subscription{Enabled: true, ID: "feed", URL: "https://Feed.example:443/private", DNSHosts: map[string][]string{"feed.example": {"10.8.0.3"}}}
	v := storeConfig(s)
	v.Routes = append(v.Routes, model.Route{ID: "first", Kind: "wireguard", Enabled: true, Tunnel: "a"}, model.Route{ID: "second", Kind: "wireguard", Enabled: true, Tunnel: "b"}, model.Route{ID: "proxy", Kind: "single", Enabled: true}, model.Route{ID: "block", Kind: "block", Enabled: true})
	v.WireGuardTunnels = []model.WireGuardTunnel{
		{ID: "a", Enabled: true, Peers: []model.WireGuardPeer{{AllowedIPs: []string{"10.8.0.0/24"}}}},
		{ID: "b", Enabled: true, Peers: []model.WireGuardPeer{{AllowedIPs: []string{"10.200.0.0/16"}}}},
	}
	if status := Statuses(v, t.TempDir())[0]; status.AutomaticRoute != "first" {
		t.Fatal("automatic outlet is not shown")
	}
	check := func(expected string, fail bool) {
		t.Helper()
		route, err := ResolveDownloadRoute(v, s)
		if (err != nil) != fail || route.ID != expected {
			t.Fatalf("expected %q, got %q %v", expected, route.ID, err)
		}
	}
	check("first", false)
	s.URL = "https://other.example/"
	check("", false)
	s.URL = "https://10.200.1.3/full"
	check("second", false)
	v.WireGuardTunnels[0].Peers[0].AllowedIPs = []string{"10.0.0.0/8"}
	check("", true)
	for _, explicit := range []string{"direct", "proxy", "second"} {
		s.DownloadRoute = explicit
		check(explicit, false)
	}
	for _, invalid := range []string{"block", "missing"} {
		s.DownloadRoute = invalid
		check("", true)
	}
	s.DownloadRoute = "first"
	v.Routes[1].Enabled = false
	check("", true)
}

func TestDownloadFailureIsIsolatedAndNoDirectFallback(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.URL.Path != "/public" {
			t.Error("private request leaked onto public path")
		}
		_, _ = w.Write([]byte("socks://user:pass@good.example:1080#Good\n"))
	}))
	defer server.Close()
	private := model.Subscription{ID: "private", URL: server.URL + "/secret", Enabled: true, DownloadRoute: "proxy", UpdateInterval: "1h"}
	public := model.Subscription{ID: "public", URL: server.URL + "/public", Enabled: true, UpdateInterval: "1h"}
	saved := storeConfig(private, public)
	saved.Routes = append(saved.Routes, model.Route{ID: "proxy", Kind: "single", Enabled: true, Node: "manual"})
	store := NodeStore{Directory: t.TempDir()}
	state := t.TempDir()
	if err := store.Save(private.ID, []model.Node{storeNode(private.ID, "private_old", "old.example")}); err != nil {
		t.Fatal(err)
	}
	opts := UpdateOptions{DownloadClient: func(v model.Intent, s model.Subscription) (*http.Client, error) {
		if s.DownloadRoute != "" {
			return nil, ErrDownloadOffline
		}
		return server.Client(), nil
	}}
	for _, id := range []string{"", private.ID} {
		_, err := UpdateWithOptions(context.Background(), server.Client(), saved, store, state, id, model.Validate, opts)
		var failure UpdateError
		if !errors.As(err, &failure) || failure.SubscriptionID != private.ID || strings.Contains(err.Error(), "secret") || calls.Load() != 1 {
			t.Fatalf("wrong result: %v calls=%d", err, calls.Load())
		}
	}
	if nodes, _ := store.Load(private.ID); len(nodes) != 1 || nodes[0].ID != "private_old" {
		t.Fatal("previous inventory was lost")
	}
	if nodes, _ := store.Load(public.ID); len(nodes) != 1 {
		t.Fatal("other feed was skipped")
	}
	if _, err := Update(context.Background(), server.Client(), saved, store, state, private.ID, model.Validate); err == nil || calls.Load() != 1 {
		t.Fatal("unsupported client went direct")
	}
	saved.Subscriptions[0].DownloadRoute = "missing"
	if model.Validate(saved).OK {
		t.Fatal("invalid download route accepted")
	}
}
