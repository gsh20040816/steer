// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

const mihomoFixture = `mixed-port: 7890
proxy-providers:
  more: {type: http, url: "https://example.invalid/secret"}
proxies:
  - {name: 東京, type: ss, server: ss.example, port: "8388", cipher: aes-128-gcm, password: 001234}
  - name: ws
    type: vmess
    uuid: 12345678-1234-4123-8123-123456789abc
    server: vm.example
    port: 443
    alterId: 2
    tls: true
    servername: tls.example
    network: ws
    ws-opts: {path: /ws, headers: {Host: ws.example}}
  - name: grpc
    type: vless
    uuid: 12345678-1234-4123-8123-123456789abc
    server: vl.example
    port: 443
    tls: true
    sni: sni.example
    network: grpc
    grpc-opts: {grpc-service-name: service}
    reality-opts: {public-key: key, short-id: 0123}
  - {type: trojan, server: tr.example, port: 443, password: p, skip-cert-verify: true}
  - {type: socks5, server: sk.example, port: 1080, username: user, password: p}
  - {type: http, server: ht.example, port: 8443, tls: true}
  - {type: hysteria2, server: hy.example, port: 443, password: p, obfs: salamander, obfs-password: abc}
  - {type: tuic, server: tu.example, port: 443, uuid: 12345678-1234-4123-8123-123456789abc, password: p}
  - {type: anytls, server: at.example, port: 443, password: p}
  - {type: secret, server: unsupported.example, port: 22}
  - {type: socks5, server: bad.example, port: [secret]}
  - {type: http, server: invalid.example, port: 99999}
  - {type: ss, server: plugin.example, port: 443, cipher: aes-128-gcm, password: secret, plugin: unknown}
rules: [MATCH,DIRECT]`

func TestMihomoNodes(t *testing.T) {
	for _, raw := range []string{"\uFEFF" + mihomoFixture, base64.StdEncoding.EncodeToString([]byte(mihomoFixture))} {
		got := ParseList(raw)
		n := got.Nodes
		if len(n) != 9 || got.Skipped != 4 {
			t.Fatalf("got %d, skipped %+v", len(n), got.SkippedReasons)
		}
		if n[0].Name != "東京" || n[0].Password != "001234" || n[1].TransportHost != "ws.example" || n[1].AlterID != 2 || n[1].TLSServerName != "tls.example" ||
			n[2].ServiceName != "service" || n[2].RealityShortID != "0123" || !n[3].Insecure || n[4].Username != "user" || n[5].TLSServerName != "ht.example" ||
			n[6].ObfsPassword != "abc" || n[7].Type != "tuic" || n[8].TLSServerName != "at.example" {
			t.Fatal("lost proxy settings")
		}
		reasons, _ := json.Marshal(got.SkippedReasons)
		if strings.Contains(string(reasons), "secret") {
			t.Fatal("unsafe diagnostic")
		}
	}
}

func TestMihomoNeverAppliesPolicy(t *testing.T) {
	for _, text := range []string{mihomoFixture, `{"proxies":[],"route":{"final":"direct"}}`} {
		if _, err := applyPolicySubscription(model.Intent{}, model.Subscription{ID: "source", Mode: "policy"}, text, nil, UpdateOptions{}); err == nil {
			t.Fatal("Mihomo must not replace policy")
		}
	}
}

func TestMihomoLinkAndMalformed(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Write([]byte(`{"proxies":[{"type":"socks5","server":"a.example","port":1080}]}`))
	}))
	defer server.Close()
	got, err := Fetch(context.Background(), server.Client(), model.Subscription{URL: server.URL})
	if err != nil || len(got.Nodes) != 1 || got.Nodes[0].Type != "socks" {
		t.Fatal("JSON link failed", err)
	}
	for _, text := range []string{"proxies: [\nsecret: value", "proxy-providers:\n  secret: http://example.org/secret", "proxies: []"} {
		got := ParseList(text)
		reasons, _ := json.Marshal(got.SkippedReasons)
		if len(got.Nodes) != 0 || strings.Contains(string(reasons), "secret") {
			t.Fatal("invalid document fell back to URI parsing")
		}
	}
}
