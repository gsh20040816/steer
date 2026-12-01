// SPDX-License-Identifier: GPL-3.0-or-later
package telemetry

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestCollectAndCloseConnection(t *testing.T) {
	closedID := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/connections":
			_, _ = w.Write([]byte(`{"downloadTotal":1024,"uploadTotal":256,"connections":[{"id":"c-1","metadata":{"network":"tcp","type":"TUN","sourceIP":"192.168.1.42","destinationIP":"1.1.1.1","destinationPort":"443","host":"dmm.co.jp"},"upload":10,"download":90,"start":"2026-12-01T00:00:00Z","chains":["jp","JP-Tokyo"],"rule":"domain_suffix","rulePayload":"dmm.co.jp"}]}`))
		case r.Method == http.MethodGet && r.URL.Path == "/proxies":
			_, _ = w.Write([]byte(`{"proxies":{"HK-01":{"name":"HK-01","type":"Shadowsocks","history":[{"delay":26}]}}}`))
		case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/connections/"):
			closedID = strings.TrimPrefix(r.URL.Path, "/connections/")
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	addr := strings.TrimPrefix(srv.URL, "http://")
	snap := Collect(context.Background(), addr)
	if !snap.Available || snap.DownloadTotal != 1024 || snap.UploadTotal != 256 {
		t.Fatalf("unexpected snapshot: %+v", snap)
	}
	if len(snap.Connections) != 1 || snap.Connections[0].Host != "dmm.co.jp" {
		t.Fatalf("unexpected connections: %+v", snap.Connections)
	}
	if snap.Proxies["HK-01"].DelayMS != 26 {
		t.Fatalf("unexpected proxies: %+v", snap.Proxies)
	}
	if err := CloseConnection(context.Background(), addr, "c-1"); err != nil {
		t.Fatalf("CloseConnection failed: %v", err)
	}
	if closedID != "c-1" {
		t.Fatalf("expected closedID c-1, got %q", closedID)
	}
}

func TestParseNFTBypassCounters(t *testing.T) {
	raw := []byte(`{"nftables":[
		{"rule":{"chain":"bypass_prerouting","expr":[{"counter":{"packets":100,"bytes":50000}}]}},
		{"rule":{"chain":"bypass_output","expr":[{"counter":{"packets":10,"bytes":4000}}]}},
		{"rule":{"chain":"dns_prerouting","expr":[{"counter":{"packets":999,"bytes":999999}}]}}
	]}`)
	stat := parseNFTBypassCounters(raw)
	if !stat.Available || stat.Packets != 110 || stat.Bytes != 54000 {
		t.Fatalf("unexpected nft bypass counters: %+v", stat)
	}
}

func TestSelectProxy(t *testing.T) {
	var (
		gotMethod      string
		gotEscapedPath string
		gotContentType string
		gotBody        map[string]string
		statusToReturn = http.StatusNoContent
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotMethod = r.Method
		gotEscapedPath = r.URL.EscapedPath()
		gotContentType = r.Header.Get("Content-Type")
		raw, _ := io.ReadAll(r.Body)
		gotBody = nil
		_ = json.Unmarshal(raw, &gotBody)
		w.WriteHeader(statusToReturn)
	}))
	defer srv.Close()

	addr := strings.TrimPrefix(srv.URL, "http://")

	// Empty groupTag or targetTag is rejected before issuing any HTTP request.
	if err := SelectProxy(context.Background(), addr, "", "steer-route-proxy-auto"); err == nil {
		t.Fatal("expected error for empty groupTag")
	}
	if err := SelectProxy(context.Background(), addr, "steer-route-proxy", "  "); err == nil {
		t.Fatal("expected error for empty targetTag")
	}
	if gotMethod != "" {
		t.Fatalf("validation failure should not hit server, got %s %s", gotMethod, gotEscapedPath)
	}

	// Valid request escapes groupTag and sends JSON body {"name": targetTag}.
	if err := SelectProxy(context.Background(), addr, "steer/route group", "steer-route-proxy-auto"); err != nil {
		t.Fatalf("SelectProxy failed: %v", err)
	}
	if gotMethod != http.MethodPut || gotEscapedPath != "/proxies/steer%2Froute%20group" {
		t.Fatalf("unexpected request: method=%q path=%q", gotMethod, gotEscapedPath)
	}
	if gotContentType != "application/json" || gotBody["name"] != "steer-route-proxy-auto" {
		t.Fatalf("unexpected payload: content-type=%q body=%#v", gotContentType, gotBody)
	}

	// Non-2xx returns an error.
	statusToReturn = http.StatusBadRequest
	if err := SelectProxy(context.Background(), addr, "steer-route-proxy", "missing"); err == nil || !strings.Contains(err.Error(), "400") {
		t.Fatalf("expected HTTP 400 error, got %v", err)
	}
}
