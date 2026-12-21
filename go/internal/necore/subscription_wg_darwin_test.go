//go:build darwin && with_wireguard && with_gvisor

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

// Two ephemeral user-space peers on lo0, no system routes or real credentials.
// The only path to the HTTPS fixture is via the receiving WireGuard peer.
func TestPrivateFeedViaLocalWireGuard(t *testing.T) {
	var calls atomic.Int32
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != "example.com" || r.TLS.ServerName != "example.com" {
			t.Error("original TLS host lost")
		}
		calls.Add(1)
		if r.URL.Path == "/speed" {
			if r.Header.Get("Range") != "bytes=0-4194303" {
				t.Error("wrong sample limit")
			}
			w.WriteHeader(http.StatusPartialContent)
			w.(http.Flusher).Flush()
			time.Sleep(80 * time.Millisecond)
			_, _ = w.Write(make([]byte, 128<<10))
			return
		}
		if r.URL.Path == "/redirect" {
			http.Redirect(w, r, "/feed", http.StatusTemporaryRedirect)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	port := server.Listener.Addr().(*net.TCPAddr).Port
	sock, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	wgPort := sock.LocalAddr().(*net.UDPAddr).Port
	sock.Close()
	pair := func() (string, string) {
		k, err := ecdh.X25519().GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return base64.StdEncoding.EncodeToString(k.Bytes()), base64.StdEncoding.EncodeToString(k.PublicKey().Bytes())
	}
	a, ap := pair()
	b, bp := pair()
	raw := fmt.Sprintf(`{"log":{"disabled":true},
 "dns":{"servers":[{"type":"hosts","tag":"static","predefined":{"example.com":"10.250.0.3"}}]},
 "endpoints":[
 {"type":"wireguard","tag":"client","system":false,"bind_interface":"lo0","address":["10.250.0.2/32"],"private_key":"%s","peers":[{"address":"127.0.0.1","port":%d,"public_key":"%s","allowed_ips":["10.250.0.3/32"]}]},
 {"type":"wireguard","tag":"receiver","system":false,"bind_interface":"lo0","address":["10.250.0.3/32"],"listen_port":%d,"private_key":"%s","peers":[{"public_key":"%s","allowed_ips":["10.250.0.2/32"]}]}
 ],
 "outbounds":[{"type":"direct","tag":"direct"},{"type":"selector","tag":"steer-route-private","outbounds":["client"]}],
 "route":{"rules":[{"inbound":["receiver"],"source_ip_cidr":["10.250.0.2/32"],"network":"tcp","port":443,"action":"route","outbound":"direct","override_address":"127.0.0.1","override_port":%d},{"action":"reject"}]}}`, a, wgPort, bp, wgPort, b, ap, port)
	dir := t.TempDir()
	engine, err := startSingBoxEngine([]byte(raw), dir, nil, nil)
	if err != nil {
		t.Fatal(strings.NewReplacer(a, "<test>", b, "<test>").Replace(err.Error()))
	}
	defer engine.Close()
	v := model.Intent{Routes: []model.Route{{ID: "private", Enabled: true, Kind: "wireguard", Tunnel: "client"}}, WireGuardTunnels: []model.WireGuardTunnel{{ID: "client", Enabled: true, Peers: []model.WireGuardPeer{{AllowedIPs: []string{"10.250.0.3/32"}}}}}}
	m := &TunnelManager{engine: engine, paths: EnvironmentPaths{RunDirectory: dir}, activeValue: v}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	for _, id := range []string{"", "private"} {
		sub := model.Subscription{URL: "https://example.com/redirect", DownloadRoute: id, DNSHosts: map[string][]string{"example.com": {"10.250.0.3"}}}
		client, err := m.downloadClient(ctx, m.paths, true)(v, sub)
		if err != nil {
			t.Fatal(err)
		}
		client.Transport.(*http.Transport).TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
		res, err := client.Get(sub.URL)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != 204 {
			t.Fatalf("status %d", res.StatusCode)
		}
	}
	if calls.Load() != 4 {
		t.Fatal("missing redirect or request")
	}
	probe := func(path string, download bool) OperationResponse {
		req := OperationRequest{Operation: "wireguard-probe", ID: "client", RouteID: "private", Target: "https://example.com/" + path, Download: download}
		transport := m.tunnelProbeTransport(ctx, req)
		if transport == nil {
			t.Fatal("missing live WG transport")
		}
		transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
		return measureTunnel(ctx, transport, req)
	}
	for _, tc := range []struct {
		path, key string
		download  bool
	}{{"", "milliseconds", false}, {"speed", "bytes_per_second", true}} {
		res := probe(tc.path, tc.download)
		var metrics map[string]int64
		if !res.OK || json.Unmarshal(res.Payload, &metrics) != nil || metrics[tc.key] <= 0 {
			t.Fatalf("probe failed: %s", res.Error)
		}
		if tc.download && metrics["bytes"] != 128<<10 {
			t.Fatal("wrong byte count")
		}
	}
	if probe("redirect", true).OK || calls.Load() != 7 {
		t.Fatal("redirect followed")
	}
	for _, req := range []OperationRequest{{ID: "client", RouteID: "missing"}, {ID: "other", RouteID: "private"}} {
		req.Target = "https://example.com/"
		if m.tunnelProbeTransport(ctx, req) != nil {
			t.Fatal("wrong tunnel accepted")
		}
	}
}
