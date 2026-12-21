// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"slices"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestDirectWireGuardSelectorPreservesMemberOrderAndICMP(t *testing.T) {
	cfg := wgIntent()
	cfg.Routes = append(cfg.Routes, model.Route{
		ID: "campus", Enabled: true, Name: "校园网", Kind: "selector", Members: []string{"direct", "wg-route"},
	})
	cfg.Rules = append([]model.Rule{
		{ID: "campus_ip", Enabled: true, IPMatch: []string{"10.77.0.3/32"}, DNSProfile: "public", Route: "campus"},
	}, cfg.Rules...)
	if got := model.Validate(cfg); !got.OK {
		t.Fatal(got.Errors)
	}
	opts := testOptions()
	opts.Target.ICMPDirectFallback = true
	out := Compile(cfg, opts)
	groups := compiledOutbounds(out.SingBox["outbounds"].([]any))
	group := groups["steer-route-campus"]
	if group["type"] != "selector" || group["default"] != "steer-route-direct" ||
		!slices.Equal(group["outbounds"].([]string), []string{"steer-route-direct", "steer-route-wg-route"}) ||
		group["interrupt_exist_connections"] != false {
		t.Fatalf("unexpected selector: %+v", group)
	}
	rules := out.SingBox["route"].(map[string]any)["rules"].([]any)
	icmp, data := 0, 0
	for i, raw := range rules {
		if raw.(map[string]any)["outbound"] != "steer-route-campus" {
			continue
		}
		if i < sniffIndex(rules) {
			icmp++
		} else {
			data++
		}
	}
	if icmp != 1 || data != 1 {
		t.Fatalf("want campus selector for ICMP and ordinary traffic, got %d and %d", icmp, data)
	}
	cfg.Routes[len(cfg.Routes)-1].Members = []string{"wg-route", "direct"}
	next := Compile(cfg, opts)
	group = compiledOutbounds(next.SingBox["outbounds"].([]any))["steer-route-campus"]
	if group["default"] != "steer-route-wg-route" || out.RuntimeDigest == next.RuntimeDigest {
		t.Fatal("selector default or runtime projection did not change")
	}
}

func TestMixedSelectorCompilesAllExitsAndUsesDirectICMPFallback(t *testing.T) {
	cfg := wgIntent()
	cfg.Routes = append(cfg.Routes, model.Route{
		ID: "office", Enabled: true, Kind: "selector", Members: []string{"proxy", "direct", "wg-route"},
	})
	cfg.Rules[len(cfg.Rules)-1].Route = "office"
	if got := model.Validate(cfg); !got.OK {
		t.Fatal(got.Errors)
	}
	opts := testOptions()
	opts.Target.ICMPDirectFallback = true
	out := Compile(cfg, opts)
	group := compiledOutbounds(out.SingBox["outbounds"].([]any))["steer-route-office"]
	if group["default"] != "steer-route-proxy" ||
		!slices.Equal(group["outbounds"].([]string), []string{"steer-route-proxy", "steer-route-direct", "steer-route-wg-route"}) {
		t.Fatalf("unexpected selector: %+v", group)
	}
	route := out.SingBox["route"].(map[string]any)
	rules := route["rules"].([]any)
	if route["final"] != "steer-route-office" || rules[sniffIndex(rules)-1].(map[string]any)["outbound"] != "steer-route-direct" {
		t.Fatal("expected data traffic through selector and direct ICMP fallback")
	}
}
