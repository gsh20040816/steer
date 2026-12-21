//go:build darwin

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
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

func TestDoHBackupScope(t *testing.T) {
	var o option.RemoteHTTPSDNSServerOptions
	o.Server = "223.5.5.5"
	o.TLS = &option.OutboundTLSOptions{Enabled: true, ServerName: o.Server}
	alt, ok := secondaryDoH(o)
	if !ok || alt.Server != "223.6.6.6" || alt.TLS.ServerName != o.Server {
		t.Fatal("backup changed TLS identity")
	}
	for _, edit := range []func(*option.RemoteHTTPSDNSServerOptions){
		func(x *option.RemoteHTTPSDNSServerOptions) { x.Detour = "campus" },
		func(x *option.RemoteHTTPSDNSServerOptions) { x.Server = "10.8.0.1" },
		func(x *option.RemoteHTTPSDNSServerOptions) { x.ServerPort = 9443 },
		func(x *option.RemoteHTTPSDNSServerOptions) { x.Path = "/custom" },
		func(x *option.RemoteHTTPSDNSServerOptions) { x.TLS.ServerName = "other.test" },
		func(x *option.RemoteHTTPSDNSServerOptions) { x.TLS.Insecure = true },
	} {
		x := o
		tls := *o.TLS
		x.TLS = &tls
		edit(&x)
		if _, ok := secondaryDoH(x); ok {
			t.Fatal("unexpected fallback for restricted DNS profile")
		}
	}
}

type fakeHTTPS struct {
	adapter.DNSTransport
	calls, resets int
	err           error
	wait          bool
}

func (f *fakeHTTPS) Exchange(ctx context.Context, q *dns.Msg) (*dns.Msg, error) {
	f.calls++
	if f.wait {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if f.err != nil {
		return nil, f.err
	}
	return new(dns.Msg).SetRcode(q, dns.RcodeNameError), nil
}
func (f *fakeHTTPS) Reset() { f.resets++ }
func TestDoHRecoveryAndCancellation(t *testing.T) {
	p, b := &fakeHTTPS{}, &fakeHTTPS{}
	d := &retryDoH{DNSTransport: p, backup: b}
	ctx := context.Background()
	q := new(dns.Msg).SetQuestion("probe.test.", dns.TypeA)
	reply, err := d.Exchange(ctx, q)
	if err != nil || reply.Rcode != dns.RcodeNameError || b.calls != 0 {
		t.Fatal("retried normal negative response")
	}
	p.err = errors.New("certificate failure")
	if _, err = d.Exchange(ctx, q); err == nil || b.calls != 0 {
		t.Fatal("unexpected TLS retry")
	}
	p.err = &net.OpError{Op: "dial", Net: "tcp", Err: syscall.EADDRNOTAVAIL}
	done := make(chan error, 1)
	d.ExchangeAsync(ctx, q, func(_ *dns.Msg, err error) { done <- err })
	if err = <-done; err != nil || b.calls != 1 {
		t.Fatal("async address error did not recover")
	}
	if _, err = d.Exchange(ctx, q); err != nil || b.calls != 2 || p.calls != 3 {
		t.Fatal("cooldown ignored")
	}
	b.err = syscall.ECONNREFUSED
	if _, err = d.Exchange(ctx, q); !errors.Is(err, syscall.ECONNREFUSED) || !errors.Is(err, syscall.EADDRNOTAVAIL) {
		t.Fatal("lost upstream errors")
	}
	d.Reset()
	if p.resets != 1 || b.resets != 1 || d.preferBackupUntil.Load() != 0 {
		t.Fatal("stale state after reset")
	}
	canceled, cancel := context.WithCancel(ctx)
	cancel()
	if _, err = d.Exchange(canceled, q); !errors.Is(err, context.Canceled) || b.calls != 3 {
		t.Fatal("retried cancelled request")
	}
	p.wait = true
	b.err = nil
	short, cancel := context.WithTimeout(ctx, 300*time.Millisecond)
	defer cancel()
	if _, err = d.Exchange(short, q); err != nil || b.calls != 4 || short.Err() != nil {
		t.Fatal("no time reserved for backup")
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
