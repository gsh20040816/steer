// SPDX-License-Identifier: GPL-3.0-or-later

package daemon

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	coreapply "github.com/gsh20040816/steer/go/internal/apply"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/telemetry"
)

type fakeDriver struct {
	doc     []byte
	applied int
}

func (d *fakeDriver) ReadConfig() ([]byte, string, error) {
	return append([]byte(nil), d.doc...), DigestBytes(d.doc), nil
}

func (d *fakeDriver) WriteConfig(doc []byte) (string, error) {
	d.doc = append([]byte(nil), doc...)
	return DigestBytes(d.doc), nil
}

func (d *fakeDriver) Validate(v model.Intent) model.Validation { return model.Validate(v) }

func (d *fakeDriver) Apply(_ context.Context, _ model.Intent) (coreapply.Result, error) {
	d.applied++
	return coreapply.Result{OK: true, Activated: true}, nil
}

func (d *fakeDriver) Status(_ context.Context) (any, error) {
	return map[string]any{"running": true, "applied": d.applied}, nil
}

func (d *fakeDriver) Probe(_ context.Context, req Request) (any, error) {
	return map[string]any{"kind": req.Kind, "ok": true}, nil
}

func validDoc(t *testing.T, enabled bool) []byte {
	t.Helper()
	intent := model.Intent{
		Main:        model.Main{ID: "main", SchemaVersion: model.SchemaVersion, Enabled: enabled, LogLevel: "warn", ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/"},
		Bootstrap:   model.Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53},
		Routes:      []model.Route{{ID: "direct", Enabled: true, Kind: "direct"}},
		DNSProfiles: []model.DNSProfile{{ID: "dns", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []model.Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "dns", Route: "direct"}},
	}
	var buf bytes.Buffer
	if err := model.EncodeJSON(&buf, intent); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestDaemonUnixSocketLifecycle(t *testing.T) {
	driver := &fakeDriver{doc: validDoc(t, false)}
	sock := filepath.Join(t.TempDir(), "steer.sock")
	srv, err := NewServer(ServerConfig{SocketPath: sock, Driver: driver})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- srv.Serve(ctx) }()

	// Wait briefly for socket bind.
	var stateResp Response
	for i := 0; i < 40; i++ {
		stateResp, err = Call(ctx, sock, Request{Operation: "state"})
		if err == nil {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if err != nil || !stateResp.OK || stateResp.Revision == "" {
		t.Fatalf("state failed: resp=%#v err=%v", stateResp, err)
	}

	// Optimistic locking rejects stale revision.
	conflict, err := Call(ctx, sock, Request{Operation: "save", Document: string(validDoc(t, true)), ExpectedRevision: "stale"})
	if err != nil || conflict.OK || conflict.ErrorCode != ErrCodeRevisionConflict {
		t.Fatalf("expected revision conflict, got %#v err=%v", conflict, err)
	}

	// Apply with valid revision succeeds.
	applyResp, err := Call(ctx, sock, Request{Operation: "apply", Document: string(validDoc(t, true)), ExpectedRevision: stateResp.Revision})
	if err != nil || !applyResp.OK || !applyResp.Saved || !applyResp.Applied {
		t.Fatalf("apply failed: %#v err=%v", applyResp, err)
	}

	// Toggle set-enabled.
	off := false
	toggleResp, err := Call(ctx, sock, Request{Operation: "set-enabled", Enabled: &off})
	if err != nil || !toggleResp.OK || !toggleResp.Applied || driver.applied != 2 {
		t.Fatalf("set-enabled failed: %#v err=%v applied=%d", toggleResp, err, driver.applied)
	}

	// Probe succeeds.
	probeResp, err := Call(ctx, sock, Request{Operation: "probe", Kind: "direct"})
	if err != nil || !probeResp.OK {
		t.Fatalf("probe failed: %#v err=%v", probeResp, err)
	}

	cancel()
	if err := <-done; err != nil {
		t.Fatalf("server shutdown error: %v", err)
	}
}

func TestDaemonSelectProxy(t *testing.T) {
	var gotPath, gotMethod string
	var gotBody map[string]string
	clash := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotMethod = r.Method
		gotPath = r.URL.EscapedPath()
		raw, _ := io.ReadAll(r.Body)
		gotBody = nil
		_ = json.Unmarshal(raw, &gotBody)
		if gotBody["name"] == "fail" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer clash.Close()

	srv, err := NewServer(ServerConfig{
		SocketPath: filepath.Join(t.TempDir(), "steer.sock"),
		ClashAddr:  strings.TrimPrefix(clash.URL, "http://"),
		Driver:     &fakeDriver{doc: validDoc(t, true)},
	})
	if err != nil {
		t.Fatal(err)
	}

	// Default clashAddr falls back to telemetry.DefaultClashAddr.
	defaultSrv, err := NewServer(ServerConfig{
		SocketPath: filepath.Join(t.TempDir(), "default.sock"),
		Driver:     &fakeDriver{doc: validDoc(t, true)},
	})
	if err != nil || defaultSrv.clashAddr() != telemetry.DefaultClashAddr {
		t.Fatalf("unexpected default clashAddr: %q err=%v", defaultSrv.clashAddr(), err)
	}

	resp := srv.Handle(context.Background(), Request{
		SchemaVersion: SchemaVersion,
		Operation:     "select-proxy",
		Group:         "steer-route-proxy",
		Target:        "steer-route-proxy-auto",
	})
	if !resp.OK || gotMethod != http.MethodPut || gotPath != "/proxies/steer-route-proxy" || gotBody["name"] != "steer-route-proxy-auto" {
		t.Fatalf("select-proxy failed: resp=%+v method=%q path=%q body=%#v", resp, gotMethod, gotPath, gotBody)
	}

	bad := srv.Handle(context.Background(), Request{
		SchemaVersion: SchemaVersion,
		Operation:     "select-proxy",
		Group:         "steer-route-proxy",
		Target:        "fail",
	})
	if bad.OK || bad.Error == "" {
		t.Fatalf("expected error on Clash 400 response, got %+v", bad)
	}

	missing := srv.Handle(context.Background(), Request{
		SchemaVersion: SchemaVersion,
		Operation:     "select-proxy",
	})
	if missing.OK || missing.Error == "" {
		t.Fatalf("expected error on empty group/target, got %+v", missing)
	}
}

func TestDaemonDelayTestAndDiff(t *testing.T) {
	var gotPath, gotURL string
	clash := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.EscapedPath()
		gotURL = r.URL.Query().Get("url")
		switch gotPath {
		case "/group/steer-route-proxy/delay":
			_, _ = w.Write([]byte(`{"steer-route-proxy-node-a":55,"steer-route-proxy-node-b":120}`))
		case "/proxies/steer-route-direct/delay":
			_, _ = w.Write([]byte(`{"delay":18}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer clash.Close()

	srv, err := NewServer(ServerConfig{
		SocketPath: filepath.Join(t.TempDir(), "steer.sock"),
		ClashAddr:  strings.TrimPrefix(clash.URL, "http://"),
		Driver:     &fakeDriver{doc: validDoc(t, true)},
	})
	if err != nil {
		t.Fatal(err)
	}

	groupResp := srv.Handle(context.Background(), Request{
		SchemaVersion: SchemaVersion,
		Operation:     "delay-test",
		Group:         "steer-route-proxy",
	})
	if !groupResp.OK || gotPath != "/group/steer-route-proxy/delay" || gotURL != "https://proxy.example/" {
		t.Fatalf("group delay-test failed: resp=%+v path=%q url=%q", groupResp, gotPath, gotURL)
	}
	var groupPayload struct {
		Delays map[string]int `json:"delays"`
	}
	if err := json.Unmarshal(groupResp.Payload, &groupPayload); err != nil || groupPayload.Delays["steer-route-proxy-node-a"] != 55 {
		t.Fatalf("unexpected group delay payload: %s err=%v", groupResp.Payload, err)
	}

	targetResp := srv.Handle(context.Background(), Request{
		SchemaVersion: SchemaVersion,
		Operation:     "delay-test",
		Target:        "steer-route-direct",
		URL:           "https://custom.example/204",
		TimeoutMS:     3000,
	})
	if !targetResp.OK || gotPath != "/proxies/steer-route-direct/delay" || gotURL != "https://custom.example/204" {
		t.Fatalf("target delay-test failed: resp=%+v path=%q url=%q", targetResp, gotPath, gotURL)
	}

	diffResp := srv.Handle(context.Background(), Request{
		SchemaVersion: SchemaVersion,
		Operation:     "diff",
		Document:      string(validDoc(t, true)),
	})
	if !diffResp.OK || !strings.Contains(string(diffResp.Payload), `"will_restart":true`) {
		t.Fatalf("diff failed: resp=%+v payload=%s", diffResp, diffResp.Payload)
	}
}
