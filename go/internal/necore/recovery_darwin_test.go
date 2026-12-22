//go:build darwin

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"encoding/json"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/sagernet/sing/common/control"
)

func TestPathAddressChangeAndWake(t *testing.T) {
	var monitor neInterfaceMonitor
	calls := 0
	monitor.RegisterCallback(func(iface *control.Interface, _ int) {
		if monitor.DefaultInterface() != iface {
			t.Error("callback received stale interface")
		}
		calls++
	})
	wifi := func(addr string) *control.Interface {
		return &control.Interface{Name: "en0", Index: 6, MTU: 1500, Addresses: []netip.Prefix{netip.MustParsePrefix(addr)}}
	}
	monitor.publish(wifi("192.0.2.1/24"))
	monitor.publish(wifi("192.0.2.1/24"))
	if calls != 1 {
		t.Fatal("unchanged path reset")
	}
	monitor.publish(wifi("192.0.2.2/24"))
	if calls != 2 {
		t.Fatal("new Wi-Fi address ignored")
	}
	monitor.publish(nil)
	monitor.publish(nil)
	monitor.publish(wifi("192.0.2.2/24"))
	if calls != 4 {
		t.Fatal("wake did not invalidate previous path exactly once")
	}
}

func TestColdStartPortPreflight(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	p := model.LocalProxy{ID: "test", Protocol: "mixed", Listen: "127.0.0.1", ListenPort: ln.Addr().(*net.TCPAddr).Port}
	if err = checkLoopbackListeners([]model.LocalProxy{p}); err != nil {
		t.Fatal("disabled port blocked startup")
	}
	p.Enabled = true
	var v model.Intent
	if err = json.Unmarshal([]byte(DefaultConfigSeedJSON), &v); err != nil {
		t.Fatal(err)
	}
	v.Main.Enabled = true
	v.LocalProxies = []model.LocalProxy{p}
	dir := t.TempDir()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(dir, "intent.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
	if err = checkColdStart(EnvironmentPaths{}, dir, nil); err == nil || !strings.Contains(err.Error(), ln.Addr().String()) {
		t.Fatal("occupied port not diagnosed")
	}
	ln.Close()
	if err = checkColdStart(EnvironmentPaths{}, dir, nil); err != nil {
		t.Fatal(err)
	}
}

func TestConflictingTunnelAddress(t *testing.T) {
	planned := []string{"198.18.0.1/30", "fdfe:dcba:9876::1/126"}
	for _, ip := range []string{"198.18.0.1", "fdfe:dcba:9876::1", "198.18.0.2", "10.8.0.101"} {
		err := checkTunnelAddresses([]net.Addr{&net.IPNet{IP: net.ParseIP(ip)}}, planned)
		if (err != nil) != (ip == "198.18.0.1" || ip == "fdfe:dcba:9876::1") {
			t.Fatalf("unexpected address conflict for %s", ip)
		}
	}
}
