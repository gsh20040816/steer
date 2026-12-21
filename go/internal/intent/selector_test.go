// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import "testing"

func TestSelectorRequiresDistinctEnabledOutboundRoutes(t *testing.T) {
	cfg := validIntent()
	cfg.WireGuardTunnels = []WireGuardTunnel{{
		ID: "wg", Enabled: true, PrivateKey: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=", Address: []string{"10.20.0.2/32"},
		Peers: []WireGuardPeer{{PublicKey: "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=", Server: "192.0.2.1", ServerPort: 51820, AllowedIPs: []string{"10.20.0.0/24"}}},
	}}
	cfg.Routes = append(cfg.Routes,
		Route{ID: "wg_route", Enabled: true, Kind: "wireguard", Tunnel: "wg"},
		Route{ID: "off", Kind: "wireguard", Tunnel: "wg"},
		Route{ID: "split", Enabled: true, Kind: "single", Node: "proxy", UDPNode: "proxy"},
		Route{ID: "campus", Enabled: true, Kind: "selector", Members: []string{"direct", "wg_route", "proxy_route"}})
	cfg.Rules[0].Route = "campus"
	if got := Validate(cfg); !got.OK {
		t.Fatal(got.Errors)
	}
	for _, tt := range []struct {
		name    string
		members []string
		code    string
	}{
		{"empty", nil, "INVALID_SELECTOR_MEMBERS"},
		{"one", []string{"direct"}, "INVALID_SELECTOR_MEMBERS"},
		{"duplicate", []string{"direct", "direct"}, "DUPLICATE_SELECTOR_MEMBER"},
		{"missing", []string{"direct", "missing"}, "DANGLING_ROUTE"},
		{"disabled", []string{"direct", "off"}, "DISABLED_ROUTE"},
		{"block", []string{"direct", "block"}, "INVALID_SELECTOR_MEMBER_KIND"},
		{"udp override", []string{"direct", "split"}, "UNSUPPORTED_SELECTOR_UDP_OVERRIDE"},
		{"recursive", []string{"direct", "campus"}, "INVALID_SELECTOR_MEMBER_KIND"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			test := cfg
			test.Routes = append([]Route(nil), cfg.Routes...)
			test.Routes[len(test.Routes)-1].Members = tt.members
			if got := Validate(test); !hasIssueForOption(got, tt.code, "members") {
				t.Fatalf("want %s, got %v", tt.code, got.Errors)
			}
		})
	}
	cfg.Routes[0].Members = []string{"direct", "wg_route"}
	if got := Validate(cfg); !hasIssueForOption(got, "UNEXPECTED_ROUTE_MEMBERS", "members") {
		t.Fatalf("direct route accepted selector members: %v", got.Errors)
	}
}
