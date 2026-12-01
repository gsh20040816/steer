// SPDX-License-Identifier: GPL-3.0-or-later

package daemon

import (
	"bytes"
	"context"
	"path/filepath"
	"testing"
	"time"

	coreapply "github.com/gsh20040816/steer/go/internal/apply"
	model "github.com/gsh20040816/steer/go/internal/intent"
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
