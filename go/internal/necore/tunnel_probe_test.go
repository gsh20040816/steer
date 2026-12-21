// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	model "github.com/gsh20040816/steer/go/internal/intent"
	"testing"
)

func TestTunnelProbeBoundaries(t *testing.T) {
	v := model.Intent{
		Subscriptions:    []model.Subscription{{URL: "https://test.invalid/private/feed?x=1"}},
		Routes:           []model.Route{{ID: "r", Kind: "wireguard", Enabled: true, Tunnel: "w"}},
		WireGuardTunnels: []model.WireGuardTunnel{{ID: "w", Enabled: true, Peers: []model.WireGuardPeer{{AllowedIPs: []string{"10.1.0.0/16", "fd01::/64"}}}}},
	}
	for _, target := range []string{"http://test.invalid", "https://a:b@test.invalid/", "https://test.invalid/?q=x", "https://test.invalid/#fragment", "https://test.invalid/private/feed", "https://10.2.0.2/", "https://[fd02::1]/"} {
		if tunnelProbeTarget(target, false, v, "w") {
			t.Fatal("unsafe or outside address accepted")
		}
	}
	for _, target := range []string{"https://test.invalid/", "https://10.1.0.2/", "https://[fd01::1]/"} {
		if !tunnelProbeTarget(target, false, v, "w") || tunnelProbeTarget(target, true, v, "w") || tunnelProbeTarget(target, false, v, "another") {
			t.Fatal("incorrect validation")
		}
	}
	m := &TunnelManager{activeValue: v}
	if m.HandleControl(OperationRequest{Operation: "wireguard-probe", ID: "w", RouteID: "r", Target: "https://test.invalid/"}).OK {
		t.Fatal("offline probe succeeded")
	}
}
