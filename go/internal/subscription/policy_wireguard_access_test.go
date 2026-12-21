// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestPolicyWireGuardAccessIsLocal(t *testing.T) {
	// Even a complete policy containing an access field cannot grant access.
	body := strings.Replace(samplePolicyConfigJSON(), `"tag": "wg-101",`,
		`"tag": "wg-101", "access":[{"source_ip_cidr":["0.0.0.0/0"],"network":"tcp","port":2222,"target":"127.0.0.1","target_port":22}],`, 1)
	refresh := func(t *testing.T, cfg model.Intent, raw string) policySyncResult {
		t.Helper()
		synced, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], raw, SubscriptionNodes(cfg, cfg.Subscriptions[0].ID), UpdateOptions{AllowWireGuard: true})
		if err != nil {
			t.Fatal(err)
		}
		if len(synced.Candidate.WireGuardTunnels) != 1 {
			t.Fatal("expected one managed tunnel")
		}
		return synced
	}
	cfg := refresh(t, basePolicyTestIntent("https://sub.example/nekobox-full.json"), body).Candidate
	if len(cfg.WireGuardTunnels[0].Access) != 0 {
		t.Fatal("remote document granted access")
	}
	cfg.WireGuardTunnels[0].Access = []model.WireGuardAccess{
		{SourceIPCIDR: []string{"10.8.0.42/32"}, Network: "tcp", Port: 22, Target: "127.0.0.1", TargetPort: 22},
	}
	// Endpoint changes should still be applied without losing local SSH.
	updated := strings.Replace(body, `"port": 51820`, `"port": 51821`, 1)
	next := refresh(t, cfg, updated).Candidate.WireGuardTunnels[0]
	if next.Peers[0].ServerPort != 51821 || !reflect.DeepEqual(next.Access, cfg.WireGuardTunnels[0].Access) {
		t.Fatal("refresh must combine the new endpoint with the saved local grant")
	}
	next.Access[0].Port = 1222
	next.Access[0].SourceIPCIDR[0] = "10.8.0.7/32"
	if old := cfg.WireGuardTunnels[0].Access[0]; old.Port != 22 || old.SourceIPCIDR[0] != "10.8.0.42/32" {
		t.Fatal("refreshed grants alias saved configuration")
	}

	rotated := refresh(t, cfg, strings.Replace(body, testWGKey(33), testWGKey(95), 1))
	if len(rotated.Candidate.WireGuardTunnels[0].Access) != 0 {
		t.Fatal("replacement peer inherited local access")
	}
	warned := false
	for _, reason := range rotated.ParseResult.SkippedReasons {
		if reason.Code == "LOCAL_ACCESS_REVIEW" {
			warned = true
		}
	}
	if !warned {
		t.Fatal("missing review notice after dropping local access")
	}
	cfg.WireGuardTunnels[0].Enabled = false
	if len(refresh(t, cfg, body).Candidate.WireGuardTunnels[0].Access) != 0 {
		t.Fatal("refresh reactivated a disabled tunnel's local grant")
	}
}

func TestPolicyWireGuardAccessIdentityAndSourceOwnership(t *testing.T) {
	fixture := func() model.WireGuardTunnel {
		return model.WireGuardTunnel{
			ID: "wg", Name: "WG", SourceSubscription: "policy", Enabled: true,
			PrivateKey: testWGKey(1), Address: []string{"10.8.0.101/32", "fd01::101/128"},
			Peers: []model.WireGuardPeer{
				{PublicKey: testWGKey(2), PreSharedKey: testWGKey(3), AllowedIPs: []string{"10.8.0.0/24", "fd01::/64"}},
				{PublicKey: testWGKey(4), AllowedIPs: []string{"10.200.64.0/22"}},
			},
			Access: []model.WireGuardAccess{
				{SourceIPCIDR: []string{"10.8.0.42/32", "fd01::42/128"}, Network: "tcp", Port: 22, Target: "127.0.0.1", TargetPort: 22},
				{SourceIPCIDR: []string{"10.8.0.128/25"}, Network: "udp", Port: 5353, Target: "::1", TargetPort: 5353},
			},
		}
	}
	for _, tc := range []struct {
		name   string
		change func(*model.WireGuardTunnel)
		want   []int
	}{
		{"same", func(n *model.WireGuardTunnel) {}, []int{0, 1}},
		{"order", func(n *model.WireGuardTunnel) {
			n.Address[0], n.Address[1] = n.Address[1], n.Address[0]
			n.Peers[0], n.Peers[1] = n.Peers[1], n.Peers[0]
		}, []int{0, 1}},
		{"subscription", func(n *model.WireGuardTunnel) { n.SourceSubscription = "other" }, nil},
		{"tunnel", func(n *model.WireGuardTunnel) { n.ID = "other" }, nil},
		{"key", func(n *model.WireGuardTunnel) { n.PrivateKey = testWGKey(11) }, nil},
		{"local address", func(n *model.WireGuardTunnel) { n.Address[0] = "10.8.0.201/32" }, nil},
		{"additional address", func(n *model.WireGuardTunnel) { n.Address = append(n.Address, "10.8.0.201/32") }, nil},
		{"peer", func(n *model.WireGuardTunnel) { n.Peers[1].PublicKey = testWGKey(12) }, nil},
		{"psk", func(n *model.WireGuardTunnel) { n.Peers[0].PreSharedKey = "" }, nil},
		{"removed peer", func(n *model.WireGuardTunnel) { n.Peers = n.Peers[:1] }, nil},
		{"additional peer", func(n *model.WireGuardTunnel) {
			n.Peers = append(n.Peers, model.WireGuardPeer{PublicKey: testWGKey(5), AllowedIPs: []string{"10.8.0.42/32"}})
		}, nil},
		{"split same peer", func(n *model.WireGuardTunnel) {
			n.Peers[0].AllowedIPs = []string{"10.8.0.0/25", "10.8.0.128/26", "10.8.0.192/26", "fd01::/64"}
		}, []int{0, 1}},
		{"lost one source", func(n *model.WireGuardTunnel) { n.Peers[0].AllowedIPs = []string{"10.8.0.0/24"} }, []int{1}},
		{"only partial subnet", func(n *model.WireGuardTunnel) {
			n.Peers[0].AllowedIPs = []string{"10.8.0.0/25", "10.8.0.128/26", "fd01::/64"}
		}, []int{0}},
		{"more specific peer", func(n *model.WireGuardTunnel) { n.Peers[1].AllowedIPs = []string{"10.8.0.42/32"} }, []int{1}},
		{"part of subnet transferred", func(n *model.WireGuardTunnel) { n.Peers[1].AllowedIPs = []string{"10.8.0.240/28"} }, []int{0}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			old, next := fixture(), fixture()
			next.Access = nil
			tc.change(&next)
			before, _ := json.Marshal([]model.WireGuardTunnel{old, next})
			got := retainedWireGuardAccess(old, next)
			after, _ := json.Marshal([]model.WireGuardTunnel{old, next})
			if string(before) != string(after) {
				t.Fatal("modified original tunnel")
			}
			var want []model.WireGuardAccess
			for _, i := range tc.want {
				want = append(want, old.Access[i])
			}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("got grants %v, want %v", got, want)
			}
		})
	}
	old := fixture()
	old.Peers[0].AllowedIPs = []string{"10.8.0.128/25"}
	if got := retainedWireGuardAccess(old, fixture()); len(got) != 1 || got[0].Network != "udp" {
		t.Fatal("expanded AllowedIPs revived an unusable grant")
	}
}
