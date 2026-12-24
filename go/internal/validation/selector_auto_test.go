// SPDX-License-Identifier: GPL-3.0-or-later

package validation

import (
	"testing"

	model "github.com/steer-org/steer/go/internal/intent"
)

func TestSelectorAutoPlatformGate(t *testing.T) {
	v := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{{
				Route:    "home",
				Mode:     "rules",
				Fallback: "proxy",
				Rules: []model.SelectorAutoRule{{
					Target: "direct",
					Probes: []model.SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"192.168.1.0/24"}}},
				}},
			}},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes:     []model.Node{{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080}},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single", Node: "n1"},
			{ID: "home", Enabled: true, Kind: "selector", Members: []string{"direct", "proxy"}},
		},
		DNSProfiles: []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "home"}},
	}

	nonMac := Validate(v, Options{SmartSwitch: false})
	if nonMac.OK || len(nonMac.Errors) == 0 || nonMac.Errors[0].Code != "PLATFORM_UNSUPPORTED_SELECTOR_AUTO" {
		t.Fatalf("expected PLATFORM_UNSUPPORTED_SELECTOR_AUTO on non-macOS, got %+v", nonMac)
	}

	mac := Validate(v, Options{SmartSwitch: true})
	if !mac.OK {
		t.Fatalf("expected SmartSwitch=true to accept selector_autos, got %+v", mac.Errors)
	}
}
