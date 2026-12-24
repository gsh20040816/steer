// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"testing"

	model "github.com/steer-org/steer/go/internal/intent"
)

func TestPruneOrphanPolicyObjectsCleansSelectorAutos(t *testing.T) {
	cfg := model.Intent{
		Main: model.Main{
			ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
			SelectorAutos: []model.SelectorAuto{{
				Route:    "sub_campus",
				Mode:     "rules",
				Fallback: "sub_wg",
				Rules: []model.SelectorAutoRule{{
					Name:   "Campus",
					Target: "direct",
					Probes: []model.SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"10.99.0.0/16"}}},
				}},
			}},
		},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Subscriptions: []model.Subscription{{
			ID: "sub1", Enabled: true, Name: "RemovedPolicy", URL: "https://sub.example/full.json", Mode: "nodes",
		}},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "sub_wg", Enabled: true, Kind: "wireguard", Tunnel: "wg1", SourceSubscription: "sub1"},
			{ID: "sub_campus", Enabled: true, Kind: "selector", Members: []string{"direct", "sub_wg"}, SourceSubscription: "sub1"},
		},
		DNSProfiles: []model.DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules: []model.Rule{
			{ID: "r1", Enabled: true, DNSProfile: "public", Route: "sub_campus", DomainMatch: []string{"full:campus.example"}, SourceSubscription: "sub1"},
			{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "sub_campus", SourceSubscription: "sub1"},
		},
	}

	pruned, changed := PruneOrphanPolicyObjects(cfg)
	if !changed {
		t.Fatal("expected PruneOrphanPolicyObjects to report change")
	}
	if len(pruned.Main.SelectorAutos) != 0 {
		t.Fatalf("expected orphan selector_auto to be removed, got %+v", pruned.Main.SelectorAutos)
	}
	if res := model.Validate(pruned); !res.OK {
		t.Fatalf("pruned config must validate OK, got %+v", res.Errors)
	}
}
