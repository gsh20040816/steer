// SPDX-License-Identifier: GPL-3.0-or-later

// Package daemon implements Steer's unified Unix Domain Socket control plane
// shared by OpenWrt (procd), Linux (systemd + steer-qt), and macOS (launchd + SteerApp).
package daemon

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	coreapply "github.com/gsh20040816/steer/go/internal/apply"
	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/subscription"
	"github.com/gsh20040816/steer/go/internal/telemetry"
	"github.com/gsh20040816/steer/go/internal/uistate"
)

const (
	SchemaVersion           = 1
	MaxMessageBytes         = 8 << 20
	MaxConnections          = 16
	DefaultRequestTimeout   = 2 * time.Minute
	ErrCodeRevisionConflict = "REVISION_CONFLICT"
	ErrCodeRevisionRequired = "EXPECTED_REVISION_REQUIRED"
)

type Request struct {
	SchemaVersion    int    `json:"schema_version"`
	Operation        string `json:"operation"`
	ID               string `json:"id,omitempty"`
	Document         string `json:"document,omitempty"`
	ExpectedRevision string `json:"expected_revision,omitempty"`
	Enabled          *bool  `json:"enabled,omitempty"`
	Kind             string `json:"kind,omitempty"`
	NodeID           string `json:"node_id,omitempty"`
	RouteID          string `json:"route_id,omitempty"`
	ConnectionID     string `json:"connection_id,omitempty"`
	Group            string `json:"group,omitempty"`
	Target           string `json:"target,omitempty"`
	URL              string `json:"url,omitempty"`
	TimeoutMS        int    `json:"timeout_ms,omitempty"`
	Lines            int    `json:"lines,omitempty"`
}

type Response struct {
	SchemaVersion int               `json:"schema_version"`
	OK            bool              `json:"ok"`
	Saved         bool              `json:"saved,omitempty"`
	Applied       bool              `json:"applied,omitempty"`
	Revision      string            `json:"revision,omitempty"`
	Status        any               `json:"status,omitempty"`
	Validation    *model.Validation `json:"validation,omitempty"`
	ApplyResult   *coreapply.Result `json:"apply_result,omitempty"`
	Payload       json.RawMessage   `json:"payload,omitempty"`
	ErrorCode     string            `json:"error_code,omitempty"`
	Error         string            `json:"error,omitempty"`
}

// Driver abstracts the platform-specific config storage, validation, apply,
// status, and probe hooks for steerd.
type Driver interface {
	ReadConfig() (doc []byte, revision string, err error)
	WriteConfig(doc []byte) (revision string, err error)
	Validate(model.Intent) model.Validation
	Apply(context.Context, model.Intent) (coreapply.Result, error)
	Status(context.Context) (any, error)
	Probe(context.Context, Request) (any, error)
}

// DiffDriver is optionally implemented by Drivers that can read the active
// runtime generation and attach subscription nodes for semantic Apply diffs.
type DiffDriver interface {
	Diff(ctx context.Context, candidate *model.Intent) (uistate.IntentDiff, error)
}

// SubscriptionDriver is optionally implemented by Drivers that expose
// subscription status, stored subscription nodes, and subscription refresh.
type SubscriptionDriver interface {
	SubscriptionStatuses() ([]subscription.Status, error)
	SubscriptionNodes(id string) (subscription.NodeList, error)
	UpdateSubscriptions(ctx context.Context, id string) ([]subscription.Status, error)
}

type ServerConfig struct {
	SocketPath     string
	AllowedGroup   string // e.g. "steer" on Linux, "admin" on macOS; empty allows root/same-uid only
	ClashAddr      string // optional; defaults to telemetry.DefaultClashAddr
	RequestTimeout time.Duration
	Driver         Driver
}

type Server struct {
	cfg        ServerConfig
	allowedGID int
	mu         sync.Mutex
	sem        chan struct{}
}

func NewServer(cfg ServerConfig) (*Server, error) {
	if cfg.Driver == nil {
		return nil, errors.New("daemon server requires a Driver")
	}
	if cfg.SocketPath == "" {
		return nil, errors.New("daemon server requires a SocketPath")
	}
	if cfg.RequestTimeout <= 0 {
		cfg.RequestTimeout = DefaultRequestTimeout
	}
	gid := -1
	if cfg.AllowedGroup != "" {
		g, err := user.LookupGroup(cfg.AllowedGroup)
		if err != nil {
			return nil, fmt.Errorf("lookup socket group %q: %w", cfg.AllowedGroup, err)
		}
		parsed, err := strconv.Atoi(g.Gid)
		if err != nil {
			return nil, fmt.Errorf("parse gid for %q: %w", cfg.AllowedGroup, err)
		}
		gid = parsed
	}
	return &Server{cfg: cfg, allowedGID: gid, sem: make(chan struct{}, MaxConnections)}, nil
}

// Serve binds the Unix socket and serves requests until ctx is cancelled.
func (s *Server) Serve(ctx context.Context) error {
	if err := os.MkdirAll(filepath.Dir(s.cfg.SocketPath), 0o755); err != nil {
		return fmt.Errorf("create socket directory: %w", err)
	}
	_ = os.Remove(s.cfg.SocketPath)
	listener, err := net.Listen("unix", s.cfg.SocketPath)
	if err != nil {
		return fmt.Errorf("listen unix %s: %w", s.cfg.SocketPath, err)
	}
	defer func() {
		_ = listener.Close()
		_ = os.Remove(s.cfg.SocketPath)
	}()
	mode := os.FileMode(0o600)
	if s.allowedGID >= 0 {
		if err := os.Chown(s.cfg.SocketPath, -1, s.allowedGID); err != nil {
			return fmt.Errorf("chown socket to gid %d: %w", s.allowedGID, err)
		}
		mode = 0o660
	}
	if err := os.Chmod(s.cfg.SocketPath, mode); err != nil {
		return fmt.Errorf("chmod socket: %w", err)
	}

	go func() {
		<-ctx.Done()
		_ = listener.Close()
	}()

	for {
		conn, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		select {
		case s.sem <- struct{}{}:
			go func(c net.Conn) {
				defer func() {
					_ = c.Close()
					<-s.sem
				}()
				s.handleConn(ctx, c)
			}(conn)
		default:
			_ = writeJSON(conn, Response{SchemaVersion: SchemaVersion, Error: "server busy"})
			_ = conn.Close()
		}
	}
}

func (s *Server) handleConn(ctx context.Context, conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(s.cfg.RequestTimeout))
	if uc, ok := conn.(*net.UnixConn); ok {
		if err := authorizePeer(uc, s.allowedGID); err != nil {
			_ = writeJSON(conn, Response{SchemaVersion: SchemaVersion, Error: err.Error()})
			return
		}
	}
	var req Request
	dec := json.NewDecoder(io.LimitReader(conn, MaxMessageBytes))
	if err := dec.Decode(&req); err != nil {
		_ = writeJSON(conn, Response{SchemaVersion: SchemaVersion, Error: fmt.Sprintf("decode request: %v", err)})
		return
	}
	reqCtx, cancel := context.WithTimeout(ctx, s.cfg.RequestTimeout)
	defer cancel()
	resp := s.Handle(reqCtx, req)
	_ = writeJSON(conn, resp)
}

func (s *Server) clashAddr() string {
	if s.cfg.ClashAddr != "" {
		return s.cfg.ClashAddr
	}
	return telemetry.DefaultClashAddr
}

// Handle dispatches one decoded control request.
func (s *Server) Handle(ctx context.Context, req Request) Response {
	resp := Response{SchemaVersion: SchemaVersion}
	if req.SchemaVersion != 0 && req.SchemaVersion != SchemaVersion {
		resp.Error = fmt.Sprintf("unsupported control schema version %d", req.SchemaVersion)
		return resp
	}
	switch req.Operation {
	case "status":
		status, err := s.cfg.Driver.Status(ctx)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		_, rev, _ := s.cfg.Driver.ReadConfig()
		resp.OK = true
		resp.Revision = rev
		resp.Status = status
		return resp

	case "state":
		doc, rev, err := s.cfg.Driver.ReadConfig()
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		status, _ := s.cfg.Driver.Status(ctx)
		resp.OK = true
		resp.Revision = rev
		resp.Status = status
		resp.Payload = json.RawMessage(doc)
		return resp

	case "save", "apply":
		s.mu.Lock()
		defer s.mu.Unlock()
		return s.handleSaveOrApply(ctx, req)

	case "set-enabled":
		s.mu.Lock()
		defer s.mu.Unlock()
		if req.Enabled == nil {
			resp.Error = "set-enabled requires enabled boolean"
			return resp
		}
		doc, rev, err := s.cfg.Driver.ReadConfig()
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		expected := req.ExpectedRevision
		if expected == "" {
			expected = rev
		}
		value, err := model.DecodeJSON(strings.NewReader(string(doc)))
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		value.Main.Enabled = *req.Enabled
		var buf strings.Builder
		if err := model.EncodeJSON(&buf, value); err != nil {
			resp.Error = err.Error()
			return resp
		}
		return s.handleSaveOrApply(ctx, Request{
			SchemaVersion:    SchemaVersion,
			Operation:        "apply",
			Document:         buf.String(),
			ExpectedRevision: expected,
		})

	case "validate":
		value, err := model.DecodeJSON(strings.NewReader(req.Document))
		if err != nil {
			resp.Error = fmt.Sprintf("decode intent: %v", err)
			return resp
		}
		validation := s.cfg.Driver.Validate(value)
		resp.OK = validation.OK
		resp.Validation = &validation
		return resp

	case "telemetry":
		snap := telemetry.Collect(ctx, s.clashAddr())
		raw, err := json.Marshal(snap)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "close-connection":
		if err := telemetry.CloseConnection(ctx, s.clashAddr(), req.ConnectionID); err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		return resp

	case "select-proxy":
		if err := telemetry.SelectProxy(ctx, s.clashAddr(), req.Group, req.Target); err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		return resp

	case "delay-test":
		probeURL := strings.TrimSpace(req.URL)
		if probeURL == "" {
			if doc, _, err := s.cfg.Driver.ReadConfig(); err == nil {
				if cfg, decErr := model.DecodeJSON(strings.NewReader(string(doc))); decErr == nil && strings.TrimSpace(cfg.Main.ProbeProxyURL) != "" {
					probeURL = cfg.Main.ProbeProxyURL
				}
			}
		}
		timeout := time.Duration(req.TimeoutMS) * time.Millisecond
		var payload any
		if strings.TrimSpace(req.Group) != "" {
			delays, err := telemetry.TestGroupDelay(ctx, s.clashAddr(), req.Group, probeURL, timeout)
			if err != nil {
				resp.Error = err.Error()
				return resp
			}
			payload = map[string]any{"group": strings.TrimSpace(req.Group), "delays": delays}
		} else if strings.TrimSpace(req.Target) != "" {
			delayMS, err := telemetry.TestProxyDelay(ctx, s.clashAddr(), req.Target, probeURL, timeout)
			if err != nil {
				resp.Error = err.Error()
				return resp
			}
			payload = map[string]any{
				"target":   strings.TrimSpace(req.Target),
				"delay_ms": delayMS,
				"delays":   map[string]int{strings.TrimSpace(req.Target): delayMS},
			}
		} else {
			resp.Error = "delay-test requires group or target"
			return resp
		}
		raw, err := json.Marshal(payload)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "diff":
		var candidate *model.Intent
		if strings.TrimSpace(req.Document) != "" {
			value, err := model.DecodeJSON(strings.NewReader(req.Document))
			if err != nil {
				resp.Error = fmt.Sprintf("decode intent: %v", err)
				return resp
			}
			candidate = &value
		}
		var diff uistate.IntentDiff
		if dd, ok := s.cfg.Driver.(DiffDriver); ok {
			var err error
			diff, err = dd.Diff(ctx, candidate)
			if err != nil {
				resp.Error = err.Error()
				return resp
			}
		} else {
			if candidate == nil {
				doc, _, err := s.cfg.Driver.ReadConfig()
				if err != nil {
					resp.Error = err.Error()
					return resp
				}
				value, err := model.DecodeJSON(strings.NewReader(string(doc)))
				if err != nil {
					resp.Error = fmt.Sprintf("decode saved intent: %v", err)
					return resp
				}
				candidate = &value
			}
			diff = uistate.BuildDiff(nil, *candidate, compiler.Options{})
		}
		raw, err := json.Marshal(diff)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "logs":
		lines := telemetry.RecentLogs(ctx, req.Lines)
		raw, err := json.Marshal(map[string]any{"lines": lines})
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "probe":
		out, err := s.cfg.Driver.Probe(ctx, req)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		raw, err := json.Marshal(out)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "subscription-status":
		sd, ok := s.cfg.Driver.(SubscriptionDriver)
		if !ok {
			resp.Error = "subscription operations are not supported by this driver"
			return resp
		}
		statuses, err := sd.SubscriptionStatuses()
		if err != nil {
			payload := subscription.ErrorPayloadOf(err)
			resp.ErrorCode = payload.ErrorCode
			resp.Error = payload.Error
			resp.Validation = payload.Validation
			return resp
		}
		raw, err := json.Marshal(map[string]any{"subscriptions": statuses})
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "subscription-nodes":
		sd, ok := s.cfg.Driver.(SubscriptionDriver)
		if !ok {
			resp.Error = "subscription operations are not supported by this driver"
			return resp
		}
		list, err := sd.SubscriptionNodes(req.ID)
		if err != nil {
			payload := subscription.ErrorPayloadOf(err)
			resp.ErrorCode = payload.ErrorCode
			resp.Error = payload.Error
			resp.Validation = payload.Validation
			return resp
		}
		raw, err := json.Marshal(list)
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	case "subscription-update":
		sd, ok := s.cfg.Driver.(SubscriptionDriver)
		if !ok {
			resp.Error = "subscription operations are not supported by this driver"
			return resp
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		statuses, err := sd.UpdateSubscriptions(ctx, req.ID)
		if err != nil {
			payload := subscription.ErrorPayloadOf(err)
			resp.ErrorCode = payload.ErrorCode
			resp.Error = payload.Error
			resp.Validation = payload.Validation
			return resp
		}
		raw, err := json.Marshal(map[string]any{"subscriptions": statuses})
		if err != nil {
			resp.Error = err.Error()
			return resp
		}
		resp.OK = true
		resp.Payload = raw
		return resp

	default:
		resp.Error = fmt.Sprintf("unsupported operation %q", req.Operation)
		return resp
	}
}

func (s *Server) handleSaveOrApply(ctx context.Context, req Request) Response {
	resp := Response{SchemaVersion: SchemaVersion}
	if req.ExpectedRevision == "" {
		resp.ErrorCode = ErrCodeRevisionRequired
		resp.Error = "expected_revision is required"
		return resp
	}
	prevDoc, currentRev, err := s.cfg.Driver.ReadConfig()
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		resp.Error = fmt.Sprintf("read current config: %v", err)
		return resp
	}
	if err == nil && currentRev != "" && currentRev != req.ExpectedRevision {
		resp.ErrorCode = ErrCodeRevisionConflict
		resp.Revision = currentRev
		resp.Error = "configuration was modified concurrently"
		return resp
	}
	value, err := model.DecodeJSON(strings.NewReader(req.Document))
	if err != nil {
		resp.Error = fmt.Sprintf("decode intent: %v", err)
		return resp
	}
	docBytes := []byte(req.Document)
	if pruned, changed := subscription.PruneOrphanPolicyObjects(value); changed {
		value = pruned
		var buf bytes.Buffer
		if encErr := model.EncodeJSON(&buf, value); encErr == nil {
			docBytes = buf.Bytes()
		}
	}
	validation := s.cfg.Driver.Validate(value)
	resp.Validation = &validation
	if !validation.OK {
		resp.Error = "configuration validation failed"
		return resp
	}
	newRev, err := s.cfg.Driver.WriteConfig(docBytes)
	if err != nil {
		resp.Error = fmt.Sprintf("write config: %v", err)
		return resp
	}
	resp.Saved = true
	resp.Revision = newRev
	if req.Operation == "save" {
		resp.OK = true
		return resp
	}
	result, applyErr := s.cfg.Driver.Apply(ctx, value)
	resp.ApplyResult = &result
	resp.Applied = result.OK
	if applyErr != nil {
		if result.RolledBack && len(prevDoc) > 0 {
			if restoredRev, restoreErr := s.cfg.Driver.WriteConfig(prevDoc); restoreErr == nil {
				resp.Saved = false
				resp.Revision = restoredRev
			}
		}
		resp.Error = applyErr.Error()
		return resp
	}
	resp.OK = true
	return resp
}

// Call sends one JSON request to a running steerd Unix socket and decodes the response.
func Call(ctx context.Context, socketPath string, req Request) (Response, error) {
	if req.SchemaVersion == 0 {
		req.SchemaVersion = SchemaVersion
	}
	var dialer net.Dialer
	conn, err := dialer.DialContext(ctx, "unix", socketPath)
	if err != nil {
		return Response{}, err
	}
	defer conn.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	if err := writeJSON(conn, req); err != nil {
		return Response{}, err
	}
	var resp Response
	if err := json.NewDecoder(io.LimitReader(conn, MaxMessageBytes)).Decode(&resp); err != nil {
		return Response{}, err
	}
	return resp, nil
}

// DigestBytes computes the canonical revision hash of a raw configuration document.
func DigestBytes(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func writeJSON(w io.Writer, value any) error {
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	return enc.Encode(value)
}
