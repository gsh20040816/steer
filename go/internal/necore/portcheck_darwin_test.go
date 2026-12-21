//go:build darwin && with_clash_api && with_gvisor && with_wireguard

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/miekg/dns"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/service"
)

type faultDoH struct {
	adapter.DNSTransport
	fail                  atomic.Bool
	calls, faults, resets atomic.Int32
}

func (d *faultDoH) Exchange(ctx context.Context, q *dns.Msg) (*dns.Msg, error) {
	d.calls.Add(1)
	if d.fail.Load() {
		d.faults.Add(1)
		return nil, &net.OpError{Op: "dial", Net: "tcp", Err: syscall.EADDRNOTAVAIL}
	}
	return d.DNSTransport.Exchange(ctx, q)
}
func (d *faultDoH) Reset() { d.DNSTransport.Reset(); d.resets.Add(1) }

// Explicit opt-in only. Read the last published policy, never start its VPN,
// WG identities, API, auto-update, system proxy or on-disk cache. Test the
// normal HTTP CONNECT and SOCKS paths with the actual embedded core.
func TestIsolatedPort(t *testing.T) {
	root := os.Getenv("STEER_PORT_TEST_ROOT")
	if root == "" {
		t.Skip("live test requires STEER_PORT_TEST_ROOT")
	}
	dir := t.TempDir()
	_, v, err := generationPaths(filepath.Join(root, "run"), filepath.Join(root, "state")).LoadCurrentIntent()
	if err != nil {
		t.Fatal("no published policy")
	}
	if len(v.RuleSets) > 0 || v.Main.DefaultInterface != "" {
		t.Fatal("expected bundled rules and auto-detected interface")
	}
	iface, err := net.InterfaceByName("en0")
	if err != nil || iface.Flags&net.FlagUp == 0 {
		t.Fatal("Wi-Fi unavailable")
	}
	const port = 19987
	v.LocalProxies = []model.LocalProxy{{ID: "probe", Enabled: true, Protocol: "mixed", Listen: "127.0.0.1", ListenPort: port}}
	if err = checkLoopbackListeners(v.LocalProxies); err != nil {
		t.Fatal(err)
	}
	v.WireGuardTunnels = nil
	var routes []model.Route
	keep := map[string]bool{}
	for _, r := range v.Routes {
		if r.Enabled && (r.Kind == "direct" || r.Kind == "single") {
			routes = append(routes, r)
			keep[r.ID] = true
		}
	}
	v.Routes = routes
	var rules []model.Rule
	for _, r := range v.Rules {
		if r.Enabled && keep[r.Route] {
			rules = append(rules, r)
		}
	}
	v.Rules = rules
	if len(rules) == 0 || !rules[len(rules)-1].Default {
		t.Fatal("missing default policy")
	}
	v.Main.LogLevel = "debug"
	c := compiler.Compile(v, compiler.Options{StateDirectory: dir, GeoDataDirectory: filepath.Join(root, "geodata-seed"), ClashAPIListen: "off", Target: compiler.Target{DNSCapture: compiler.DNSCapture{Mode: compiler.DNSCaptureNone}}})
	doc := c.SingBox
	delete(doc, "experimental")
	delete(doc, "http_clients")
	routing := doc["route"].(map[string]any)
	delete(routing, "default_http_client")
	var sets []any
	for _, s := range c.GeoRuleSets {
		sets = append(sets, map[string]any{"type": "local", "format": "binary", "tag": s.Tag, "path": s.InitialPath})
	}
	routing["rule_set"] = sets
	for _, entry := range doc["outbounds"].([]any) {
		o := entry.(map[string]any)
		if o["type"] == "urltest" {
			o["type"] = "selector"
			for k := range o {
				if k != "tag" && k != "outbounds" && k != "type" {
					delete(o, k)
				}
			}
		}
	}
	if doc["endpoints"] != nil || len(doc["inbounds"].([]any)) != 1 || routing["auto_detect_interface"] != true {
		t.Fatal("unsafe test plan")
	}
	raw, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	platform := NewNEPlatformInterface()
	platform.UpdateDefaultInterface(iface.Name, iface.Index)
	ctx, cancel := context.WithCancel(newBoxBaseContext(dir, platform))
	defer cancel()
	var pri, alt *faultDoH
	reg := service.FromContext[adapter.DNSTransportRegistry](ctx).(*boxdns.TransportRegistry)
	boxdns.RegisterTransport(reg, "https", func(ctx context.Context, l log.ContextLogger, tag string, o option.RemoteHTTPSDNSServerOptions) (adapter.DNSTransport, error) {
		d, e := newResilientHTTPS(ctx, l, tag, o)
		if r, ok := d.(*retryDoH); ok {
			pri = &faultDoH{DNSTransport: r.DNSTransport}
			alt = &faultDoH{DNSTransport: r.backup}
			r.DNSTransport = pri
			r.backup = alt
		}
		return d, e
	})
	opts, err := parseSingBoxOptions(ctx, raw)
	if err != nil {
		t.Fatalf("invalid isolated configuration: %T", err)
	}
	buf := newLogBuffer(400, "")
	instance, err := box.New(box.Options{Context: ctx, Options: opts, PlatformLogWriter: buf})
	if err != nil {
		t.Fatalf("invalid core configuration: %T", err)
	}
	defer instance.Close()
	if pri == nil || alt == nil {
		t.Fatal("retry transport inactive")
	}
	if err = instance.Start(); err != nil {
		t.Fatalf("isolated core startup: %T", err)
	}
	if checkLoopbackListeners(v.LocalProxies) == nil {
		t.Fatal("port conflict not detected")
	}
	router := service.FromContext[adapter.DNSRouter](ctx)
	t.Logf("127.0.0.1:%d, %d nodes, %d policy rules, %d local geo sets, %s", port, len(v.Nodes), len(rules), len(sets), iface.Name)
	probe := func(scheme, target string, expect int) {
		t.Helper()
		address, _ := url.Parse(fmt.Sprintf("%s://127.0.0.1:%d", scheme, port))
		tr := &http.Transport{Proxy: http.ProxyURL(address), DisableKeepAlives: true}
		defer tr.CloseIdleConnections()
		client := &http.Client{Transport: tr, Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		buf.mu.Lock()
		buf.lines = nil
		buf.mu.Unlock()
		start := time.Now()
		res, e := client.Get(target)
		if e != nil {
			hints := map[string]bool{}
			for _, line := range buf.Snapshot(60) {
				for _, word := range []string{"timeout", "no route", "invalid", "refused", "no such host", "unreachable", "assign requested", "EOF", "handshake", "no addresses", "reset by peer", "dns: lookup succeed", "dns: exchanged", "outbound/vless", "outbound/direct", "canceled", "no suitable", "empty response", "deprecated", "missing default", "not found", "deadline exceeded", "certificate", "exchange failed", "lookup failed"} {
					if strings.Contains(line, word) {
						hints[word] = true
					}
				}
			}
			t.Errorf("%s %s failed: %v, events=%v", scheme, target, e, hints)
			return
		}
		res.Body.Close()
		if res.StatusCode != expect {
			t.Errorf("%s %s status %d", scheme, target, res.StatusCode)
		}
		route := "unknown"
		for _, line := range buf.Snapshot(100) {
			if strings.Contains(line, "outbound/direct[") {
				route = "direct"
			}
			if strings.Contains(line, "outbound/vless[") {
				route = "vless"
			}
		}
		want := "direct"
		if strings.Contains(target, "www.google.com") {
			want = "vless"
		}
		if route != want {
			t.Errorf("%s unexpected route: %s", target, route)
		}
		t.Logf("%s %s %d %s %v", scheme, target, res.StatusCode, route, time.Since(start).Round(time.Millisecond))
	}
	for _, mode := range []string{"normal", "EADDRNOTAVAIL", "wake"} {
		if mode == "wake" {
			old := pri.resets.Load()
			platform.UpdateDefaultInterface("", 0)
			platform.UpdateDefaultInterface(iface.Name, iface.Index)
			deadline := time.Now().Add(3 * time.Second)
			for pri.resets.Load() == old && time.Now().Before(deadline) {
				time.Sleep(10 * time.Millisecond)
			}
			if pri.resets.Load() == old {
				t.Fatal("missing reset after wake")
			}
		}
		pri.fail.Store(mode == "EADDRNOTAVAIL")
		router.ClearCache()
		p, b := pri.calls.Load(), alt.calls.Load()
		probe("http", "https://www.baidu.com/", 200)
		probe("socks5h", "https://www.gstatic.com/generate_204", 204)
		probe("http", "https://www.google.com/generate_204", 204)
		primary, backup := pri.calls.Load()-p, alt.calls.Load()-b
		t.Logf("%s primary=%d backup=%d injected=%d resets=%d", mode, primary, backup, pri.faults.Load(), pri.resets.Load())
		if primary == 0 || (mode == "EADDRNOTAVAIL" && (pri.faults.Load() == 0 || backup == 0)) || (mode != "EADDRNOTAVAIL" && backup != 0) {
			t.Errorf("unexpected DNS path for %s", mode)
		}
	}
}
