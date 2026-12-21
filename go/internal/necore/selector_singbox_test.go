// SPDX-License-Identifier: GPL-3.0-or-later
//go:build with_clash_api && with_wireguard && with_gvisor

package necore

import (
	"context"
	"encoding/json"
	"path/filepath"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
	macosplatform "github.com/gsh20040816/steer/go/internal/platform/macos"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/protocol/group"
)

// Check the NE settings and the embedded sing-box registries. No tunnel is
// started, and the fixture never uses the production container or network.
func TestNESelectorCandidate(t *testing.T) {
	dir := t.TempDir()
	paths := EnvironmentPaths{StateDirectory: filepath.Join(dir, "state"), RunDirectory: filepath.Join(dir, "run")}
	cfg := model.Intent{
		Main: model.Main{ID: "main", SchemaVersion: model.SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://direct.test/", ProbeProxyURL: "https://proxy.test/", SpeedtestProxyURL: "https://speed.test/"},
		Bootstrap: model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53},
		Nodes:     []model.Node{{ID: "test_node", Enabled: true, Type: "socks", Server: "192.0.2.2", ServerPort: 1080}},
		WireGuardTunnels: []model.WireGuardTunnel{{
			ID: "wg", Enabled: true, PrivateKey: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=", Address: []string{"10.20.0.2/32"},
			Peers: []model.WireGuardPeer{{PublicKey: "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=", Server: "192.0.2.1", ServerPort: 51820, AllowedIPs: []string{"10.20.0.0/24"}}},
		}},
		Routes: []model.Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "campus", Enabled: true, Name: "校园网", Kind: "selector", Members: []string{"direct", "wg_route", "proxy"}},
			{ID: "wg_route", Enabled: true, Kind: "wireguard", Tunnel: "wg"},
			{ID: "proxy", Enabled: true, Kind: "single", Node: "test_node"},
		},
		DNSProfiles: []model.DNSProfile{{ID: "dns", Enabled: true, Protocol: "udp", Server: "10.20.0.1", ServerPort: 53}},
		Rules: []model.Rule{
			{ID: "campus_rule", Enabled: true, DomainMatch: []string{"domain:campus.test"}, DNSProfile: "dns", Route: "campus"},
			{ID: "campus_ip", Enabled: true, IPMatch: []string{"10.20.0.3/32"}, DNSProfile: "dns", Route: "campus"},
			{ID: "default", Enabled: true, Default: true, DNSProfile: "dns", Route: "direct"},
		},
	}
	if check := macosplatform.Validate(cfg); !check.OK {
		t.Fatalf("macOS selector validation: %v", check.Errors)
	}
	candidate, err := prepareNECandidate(paths, cfg)
	if err != nil {
		t.Fatalf("prepare NE selector candidate: %v", err)
	}
	if len(candidate.settings.IPv4IncludedRoutes) == 0 {
		t.Fatal("selector candidate lacks NE routes")
	}

	// Link only the two selector objects. Do not start the Box, the endpoint,
	// any listener or the cache. Use the same selection method as Clash API.
	ctx, cancel := context.WithCancel(newBoxBaseContext(dir, &checkPlatformStub{}))
	defer cancel()
	raw, err := json.Marshal(candidate.compiled.SingBox)
	if err != nil {
		t.Fatal(err)
	}
	opts, err := parseSingBoxOptions(ctx, raw)
	if err != nil {
		t.Fatal(err)
	}
	opts.Experimental = nil
	instance, err := box.New(box.Options{Context: ctx, Options: opts})
	if err != nil {
		t.Fatal(err)
	}
	defer instance.Close()
	link := func(tag string) *group.Selector {
		t.Helper()
		outbound, found := instance.Outbound().Outbound(tag)
		sel, ok := outbound.(*group.Selector)
		if !found || !ok {
			t.Fatalf("missing selector %q", tag)
		}
		if err := sel.Start(adapter.StartStateStart, nil); err != nil {
			t.Fatal(err)
		}
		return sel
	}
	wg := link("steer-route-wg_route")
	campus := link("steer-route-campus")
	if campus.Selected("tcp").Tag() != "steer-route-direct" ||
		!campus.SelectOutbound(wg.Tag()) || campus.Selected("udp") != wg ||
		wg.Selected("tcp").Tag() != "steer-wg-wg" ||
		campus.SelectOutbound("steer-wg-wg") ||
		!campus.SelectOutbound("steer-route-proxy") || campus.Selected("tcp").Tag() != "steer-route-proxy" ||
		!campus.SelectOutbound("steer-route-direct") || campus.Selected("udp").Tag() != "steer-route-direct" {
		t.Fatal("could not switch through WireGuard and proxy and restore direct")
	}
}
