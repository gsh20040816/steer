//go:build darwin && with_clash_api

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

// Opt-in local integration check. Never load a saved configuration or start
// a tunnel. Pass the test connection only to a Swift ownership assertion.
func TestMixedConnectionOwner(t *testing.T) {
	if os.Getenv("STEER_OWNER_TEST") != "1" {
		t.Skip("set STEER_OWNER_TEST=1 to run the local Swift ownership test on port 19987")
	}
	probe := filepath.Join(t.TempDir(), "Example Browser.app/Contents/Frameworks/Worker.app/Contents/MacOS/Network Worker")
	if err := os.MkdirAll(filepath.Dir(probe), 0700); err != nil {
		t.Fatal(err)
	}
	build := exec.Command("/usr/bin/xcrun", "swiftc", "../../../macos/SteerApp/ConnectionOwners.swift", "testdata/OwnershipCheck.swift", "-o", probe)
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("compile helper: %v %s", err, output)
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	api := l.Addr().String()
	l.Close()
	raw := []byte(fmt.Sprintf(`{"log":{"disabled":true},"experimental":{"clash_api":{"external_controller":"%s"}},"inbounds":[{"type":"mixed","tag":"steer-local-test","listen":"127.0.0.1","listen_port":19987}],"outbounds":[{"type":"direct","tag":"direct"}]}`, api))
	engine, err := startSingBoxEngine(raw, t.TempDir(), nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.Close()
	m := &TunnelManager{engine: engine, clashAddr: api, activeValue: model.Intent{LocalProxies: []model.LocalProxy{{ID: "test", Enabled: true, Protocol: "mixed", Listen: "127.0.0.1", ListenPort: 19987}}}}
	for _, scheme := range []string{"http", "socks5h", "helper"} {
		t.Run(scheme, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			reached := make(chan struct{}, 1)
			release := make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				reached <- struct{}{}
				select {
				case <-release:
				case <-ctx.Done():
				}
				w.WriteHeader(204)
			}))
			defer server.Close()
			defer close(release)
			cmd := exec.CommandContext(ctx, "/usr/bin/curl", "-q", "--noproxy", "", "--proxy", scheme+"://127.0.0.1:19987", "--max-time", "7", "--silent", server.URL)
			if scheme == "helper" {
				cmd = exec.CommandContext(ctx, probe, "client", server.URL)
			}
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			defer func() { cancel(); _ = cmd.Wait() }()
			select {
			case <-ctx.Done():
				t.Fatal("request did not reach local test server")
			case <-reached:
			}
			data := m.handleTelemetry(OperationRequest{Operation: "telemetry"}).Telemetry
			if data == nil {
				t.Fatal("no telemetry")
			}
			for _, c := range data.Connections {
				if c.DestinationPort != strconv.Itoa(server.Listener.Addr().(*net.TCPAddr).Port) {
					continue
				}
				if c.SourceIP != "127.0.0.1" || c.SourcePort == "" || c.Network != "TCP" || c.ListenerPort != 19987 {
					t.Fatal("missing source tuple")
				}
				input, _ := json.Marshal(c)
				check := exec.CommandContext(ctx, probe, strconv.Itoa(cmd.Process.Pid), scheme)
				check.Stdin = bytes.NewReader(input)
				if err := check.Run(); err != nil {
					t.Fatalf("owner for %s: %v", c.Type, err)
				}
				t.Log("verified source process and PID via", c.Type)
				return
			}
			t.Fatal("test connection missing")
		})
	}
}
