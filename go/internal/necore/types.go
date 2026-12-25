// SPDX-License-Identifier: GPL-3.0-or-later

// Package necore embeds sing-box and Steer's canonical configuration lifecycle
// inside the macOS app and NEPacketTunnelProvider system extension.
package necore

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	C "github.com/sagernet/sing-box/constant"
	singlog "github.com/sagernet/sing-box/log"
	coreapply "github.com/steer-org/steer/go/internal/apply"
	model "github.com/steer-org/steer/go/internal/intent"
	macosplatform "github.com/steer-org/steer/go/internal/platform/macos"
	"github.com/steer-org/steer/go/internal/telemetry"
)

const (
	SchemaVersion           = 1
	ErrorRevisionConflict   = "REVISION_CONFLICT"
	ErrorRevisionRequired   = "EXPECTED_REVISION_REQUIRED"
	ErrorTunnelFatal        = "TUNNEL_FATAL"
	maxDocumentBytes        = 4 << 20
	maxLogFileBytes         = 512 << 10
	maxLogTailReadBytes     = 128 << 10
	maxLogRetentionAge      = 24 * time.Hour
	defaultLogRingCapacity  = 400
	defaultTelemetryTimeout = 2500 * time.Millisecond
)

// SteerVersion and EmbeddedTagsCSV are injected at archive build time via -ldflags -X.
var SteerVersion = "0.16.0-alpha.10"

var EmbeddedTagsCSV = "with_clash_api,with_gvisor,with_naive_outbound,with_quic,with_utls,with_wireguard"

func EmbeddedSingBoxTags() []string {
	if EmbeddedTagsCSV == "" {
		return nil
	}
	return strings.Split(EmbeddedTagsCSV, ",")
}

const DefaultConfigSeedJSON = `{
  "main": {
    "id": "main",
    "schema_version": 10,
    "enabled": false,
    "log_level": "warn",
    "probe_direct": "https://www.baidu.com/",
    "probe_proxy": "https://www.google.com/generate_204",
    "speedtest_proxy": "https://speed.cloudflare.com/__down?bytes=1000000",
    "dns_cache_capacity": 32768
  },
  "bootstrap": {
    "id": "bootstrap",
    "protocol": "udp",
    "server": "1.1.1.1",
    "server_port": 53,
    "strategy": "prefer_ipv4"
  },
  "nodes": [],
  "subscriptions": [],
  "routes": [
    {"id": "direct", "enabled": true, "kind": "direct"},
    {"id": "block", "enabled": true, "kind": "block"}
  ],
  "dns_profiles": [
    {"id": "public", "enabled": true, "protocol": "udp", "server": "1.1.1.1", "server_port": 53}
  ],
  "local_proxies": [],
  "rules": [
    {"id": "default", "enabled": true, "default": true, "dns_profile": "public", "route": "direct"}
  ]
}
`

type EnvironmentPaths struct {
	ConfigPath             string `json:"config_path"`
	StateDirectory         string `json:"state_directory"`
	RunDirectory           string `json:"run_directory"`
	GeoDataDirectory       string `json:"geodata_directory"`
	LogPath                string `json:"log_path,omitempty"`
	LegacySupportDirectory string `json:"legacy_support_directory,omitempty"`
}

func (p EnvironmentPaths) Normalized() EnvironmentPaths {
	out := p
	if out.LogPath == "" && out.RunDirectory != "" {
		out.LogPath = filepath.Join(out.RunDirectory, "logs", "tunnel.log")
	}
	return out
}

func (p EnvironmentPaths) BackendOptions() macosplatform.BackendOptions {
	return macosplatform.BackendOptions{
		RunDirectory:     p.RunDirectory,
		StateDirectory:   p.StateDirectory,
		GeoDataDirectory: p.GeoDataDirectory,
	}
}

type OperationRequest struct {
	Operation        string           `json:"operation"`
	Paths            EnvironmentPaths `json:"paths"`
	Document         string           `json:"document,omitempty"`
	DownloadPath     string           `json:"download_path,omitempty"`
	ExpectedRevision string           `json:"expected_revision,omitempty"`
	ID               string           `json:"id,omitempty"`
	Kind             string           `json:"kind,omitempty"`
	NodeID           string           `json:"node_id,omitempty"`
	RouteID          string           `json:"route_id,omitempty"`
	ConnectionID     string           `json:"connection_id,omitempty"`
	Group            string           `json:"group,omitempty"`
	Target           string           `json:"target,omitempty"`
	Addresses        []string         `json:"addresses,omitempty"`
	Port             uint16           `json:"port,omitempty"`
	QuerySystem      bool             `json:"query_system,omitempty"`
	TimeoutMS        int              `json:"timeout_ms,omitempty"`
	Download         bool             `json:"download,omitempty"`
	Enabled          *bool            `json:"enabled,omitempty"`
	TunnelConnected  bool             `json:"tunnel_connected,omitempty"`
	TunnelError      string           `json:"tunnel_error,omitempty"`
	Applied          bool             `json:"applied,omitempty"`
	Restarted        bool             `json:"restarted,omitempty"`
	Unchanged        bool             `json:"unchanged,omitempty"`
	CandidateDir     string           `json:"candidate_dir,omitempty"`
}

type PreparePayload struct {
	Enabled             bool                             `json:"enabled"`
	CandidateGeneration string                           `json:"candidate_generation,omitempty"`
	GenerationID        string                           `json:"generation_id,omitempty"`
	IntentDigest        string                           `json:"intent_digest,omitempty"`
	RuntimeDigest       string                           `json:"runtime_digest,omitempty"`
	Unchanged           bool                             `json:"unchanged"`
	NetworkSettings     *macosplatform.NENetworkSettings `json:"network_settings,omitempty"`
	ConfigDocument      string                           `json:"config_document,omitempty"`
}

type OperationResponse struct {
	SchemaVersion int                   `json:"schema_version"`
	OK            bool                  `json:"ok"`
	Saved         bool                  `json:"saved,omitempty"`
	Applied       bool                  `json:"applied,omitempty"`
	Revision      string                `json:"revision,omitempty"`
	Status        *macosplatform.Status `json:"status,omitempty"`
	Validation    *model.Validation     `json:"validation,omitempty"`
	ApplyResult   *coreapply.Result     `json:"apply_result,omitempty"`
	Telemetry     *telemetry.Snapshot   `json:"telemetry,omitempty"`
	Prepare       *PreparePayload       `json:"prepare,omitempty"`
	Payload       json.RawMessage       `json:"payload,omitempty"`
	ErrorCode     string                `json:"error_code,omitempty"`
	Error         string                `json:"error,omitempty"`
}

type TunnelStartRequest struct {
	Paths        EnvironmentPaths `json:"paths"`
	CandidateDir string           `json:"candidate_dir,omitempty"`
}

func SingBoxVersion() string {
	return C.Version
}

func computeRevision(content []byte) string {
	sum := sha256.Sum256(content)
	return "sha256-" + hex.EncodeToString(sum[:])
}

func normalizeDocument(content []byte) []byte {
	if len(content) > 0 && content[len(content)-1] == '\n' {
		return content
	}
	return append(append([]byte{}, content...), '\n')
}

type logBuffer struct {
	mu       sync.Mutex
	lines    []string
	maxLines int
	filePath string
	file     *os.File
	fileSize int64
}

func newLogBuffer(maxLines int, filePath string) *logBuffer {
	if maxLines <= 0 {
		maxLines = defaultLogRingCapacity
	}
	pruneExpiredLogFiles(filePath, maxLogRetentionAge)
	return &logBuffer{maxLines: maxLines, filePath: filePath}
}

func (b *logBuffer) WriteMessage(_ singlog.Level, message string) {
	b.appendLine(message)
}

func (b *logBuffer) Close() {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.file != nil {
		_ = b.file.Close()
		b.file = nil
	}
}

func (b *logBuffer) Clear() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.lines = nil
	if b.file != nil {
		_ = b.file.Close()
		b.file = nil
	}
	b.fileSize = 0
	clearLogFiles(b.filePath)
}

func hasWallClockPrefix(s string) bool {
	if len(s) < 19 {
		return false
	}
	return s[4] == '-' && s[7] == '-' && (s[10] == ' ' || s[10] == 'T') && s[13] == ':' && s[16] == ':' &&
		s[0] >= '0' && s[0] <= '9' && s[1] >= '0' && s[1] <= '9' && s[2] >= '0' && s[2] <= '9' && s[3] >= '0' && s[3] <= '9'
}

func formatLogLineWithTimestamp(clean string, now time.Time) string {
	if hasWallClockPrefix(clean) {
		return clean
	}
	return now.Format("2006-01-02 15:04:05") + " " + clean
}

func pruneExpiredLogFiles(filePath string, maxAge time.Duration) {
	if filePath == "" || maxAge <= 0 {
		return
	}
	now := time.Now()
	for _, p := range []string{filePath, filePath + ".1"} {
		info, err := os.Stat(p)
		if err != nil {
			continue
		}
		if now.Sub(info.ModTime()) > maxAge {
			_ = os.Remove(p)
		}
	}
}

func clearLogFiles(filePath string) {
	if filePath == "" {
		return
	}
	for _, p := range []string{filePath, filePath + ".1"} {
		_ = os.Remove(p)
	}
}

func (b *logBuffer) appendLine(line string) {
	clean := strings.TrimSpace(line)
	if clean == "" {
		return
	}
	stamped := formatLogLineWithTimestamp(clean, time.Now())
	b.mu.Lock()
	defer b.mu.Unlock()

	b.lines = append(b.lines, stamped)
	if len(b.lines) > b.maxLines {
		b.lines = append([]string(nil), b.lines[len(b.lines)-b.maxLines:]...)
	}
	if b.filePath == "" {
		return
	}
	entryLen := int64(len(stamped) + 1)
	if b.file == nil {
		_ = os.MkdirAll(filepath.Dir(b.filePath), 0o700)
		pruneExpiredLogFiles(b.filePath, maxLogRetentionAge)
		if info, err := os.Stat(b.filePath); err == nil {
			b.fileSize = info.Size()
		} else {
			b.fileSize = 0
		}
		if f, err := os.OpenFile(b.filePath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600); err == nil {
			b.file = f
		}
	}
	if b.file != nil && b.fileSize+entryLen > maxLogFileBytes {
		_ = b.file.Close()
		b.file = nil
		_ = os.Rename(b.filePath, b.filePath+".1")
		b.fileSize = 0
		if f, err := os.OpenFile(b.filePath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600); err == nil {
			b.file = f
		}
	}
	if b.file != nil {
		if n, err := b.file.WriteString(stamped + "\n"); err == nil {
			b.fileSize += int64(n)
		}
	}
}

func (b *logBuffer) Snapshot(limit int) []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	if limit <= 0 || limit >= len(b.lines) {
		return append([]string(nil), b.lines...)
	}
	return append([]string(nil), b.lines[len(b.lines)-limit:]...)
}

func filterLinesWithinAge(lines []string, now time.Time, maxAge time.Duration) []string {
	if len(lines) == 0 || maxAge <= 0 {
		return lines
	}
	cutoff := now.Add(-maxAge)
	loc := now.Location()
	out := make([]string, 0, len(lines))
	for _, line := range lines {
		if hasWallClockPrefix(line) {
			if ts, err := time.ParseInLocation("2006-01-02 15:04:05", line[:19], loc); err == nil {
				if ts.Before(cutoff) {
					continue
				}
			}
		}
		out = append(out, line)
	}
	return out
}

func (b *logBuffer) SnapshotOrTail(limit int) []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	if limit <= 0 {
		limit = defaultLogRingCapacity
	}
	now := time.Now()
	b.lines = filterLinesWithinAge(b.lines, now, maxLogRetentionAge)
	if len(b.lines) >= limit {
		return append([]string(nil), b.lines[len(b.lines)-limit:]...)
	}
	if b.filePath != "" {
		// Never unlink b.filePath while b.file holds an open fd; close first if expired.
		if info, err := os.Stat(b.filePath); err == nil && now.Sub(info.ModTime()) > maxLogRetentionAge {
			if b.file != nil {
				_ = b.file.Close()
				b.file = nil
			}
			b.fileSize = 0
			_ = os.Remove(b.filePath)
		} else if b.file != nil {
			_ = b.file.Sync()
		}
		if lines := readBoundedLogTail(b.filePath, limit); len(lines) > 0 {
			return lines
		}
	}
	return append([]string(nil), b.lines...)
}

func readBoundedLogTail(filePath string, limit int) []string {
	if filePath == "" {
		return nil
	}
	pruneExpiredLogFiles(filePath, maxLogRetentionAge)
	now := time.Now()
	readChunk := func(p string) string {
		f, err := os.Open(p)
		if err != nil {
			return ""
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil || info.Size() == 0 {
			return ""
		}
		truncated := info.Size() > maxLogTailReadBytes
		if truncated {
			if _, err := f.Seek(info.Size()-maxLogTailReadBytes, io.SeekStart); err != nil {
				return ""
			}
		}
		buf, err := io.ReadAll(io.LimitReader(f, maxLogTailReadBytes))
		if err != nil {
			return ""
		}
		s := string(buf)
		if truncated {
			if idx := strings.IndexByte(s, '\n'); idx >= 0 {
				s = s[idx+1:]
			}
		}
		return s
	}

	lines := filterLinesWithinAge(tailLines(readChunk(filePath), limit), now, maxLogRetentionAge)
	if limit > 0 && len(lines) < limit {
		if prev := readChunk(filePath + ".1"); prev != "" {
			prevLines := filterLinesWithinAge(tailLines(prev, limit), now, maxLogRetentionAge)
			if need := limit - len(lines); len(prevLines) > need {
				prevLines = prevLines[len(prevLines)-need:]
			}
			lines = append(prevLines, lines...)
		}
	}
	return lines
}
