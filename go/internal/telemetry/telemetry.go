// SPDX-License-Identifier: GPL-3.0-or-later

// Package telemetry reads live runtime metrics (connections, traffic totals,
// proxy delays, kernel 0x2024 nftables bypass counters, and recent logs) from
// sing-box's local Clash API and OS subsystems.
package telemetry

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/steer-org/steer/go/internal/compiler"
)

const (
	// DefaultClashAddr is the default local Clash API controller address used by sing-box.
	DefaultClashAddr    = compiler.DefaultClashAPIListen
	DefaultDelayTimeout = 5 * time.Second
	DefaultDelayURL     = "https://www.gstatic.com/generate_204"
)

type Connection struct {
	ID              string   `json:"id"`
	Host            string   `json:"host"`
	DestinationIP   string   `json:"destination_ip,omitempty"`
	DestinationPort string   `json:"destination_port,omitempty"`
	SourceIP        string   `json:"source_ip,omitempty"`
	SourcePort      string   `json:"source_port,omitempty"`
	ListenerPort    int      `json:"listener_port,omitempty"`
	Network         string   `json:"network,omitempty"`
	Type            string   `json:"type,omitempty"`
	Rule            string   `json:"rule,omitempty"`
	RulePayload     string   `json:"rule_payload,omitempty"`
	Chains          []string `json:"chains,omitempty"`
	Upload          uint64   `json:"upload"`
	Download        uint64   `json:"download"`
	Start           string   `json:"start,omitempty"`
}

type Proxy struct {
	Name    string   `json:"name"`
	Type    string   `json:"type,omitempty"`
	Now     string   `json:"now,omitempty"`
	All     []string `json:"all,omitempty"`
	DelayMS int      `json:"delay_ms,omitempty"`
}

type KernelBypassStat struct {
	Available bool   `json:"available"`
	Packets   uint64 `json:"packets"`
	Bytes     uint64 `json:"bytes"`
}

type SmartSwitchStatus struct {
	RouteID         string `json:"route_id"`
	PolicyID        string `json:"policy_id,omitempty"`
	PolicyName      string `json:"policy_name,omitempty"`
	UDP             bool   `json:"udp,omitempty"`
	GroupTag        string `json:"group_tag,omitempty"`
	AutoTag         string `json:"auto_tag"`
	Active          bool   `json:"active,omitempty"`
	Mode            string `json:"mode"`
	Target          string `json:"target"`
	TargetTag       string `json:"target_tag"`
	MatchedRule     string `json:"matched_rule,omitempty"`
	Detail          string `json:"detail,omitempty"`
	Error           string `json:"error,omitempty"`
	UsedFallback    bool   `json:"used_fallback,omitempty"`
	LastTrigger     string `json:"last_trigger,omitempty"`
	LastCheckedUnix int64  `json:"last_checked_unix,omitempty"`
	LatencyMS       int    `json:"latency_ms,omitempty"`
}

type Snapshot struct {
	Available       bool                         `json:"available"`
	ClashAddr       string                       `json:"clash_addr"`
	DownloadTotal   uint64                       `json:"download_total"`
	UploadTotal     uint64                       `json:"upload_total"`
	Connections     []Connection                 `json:"connections"`
	Proxies         map[string]Proxy             `json:"proxies,omitempty"`
	SmartSwitches   map[string]SmartSwitchStatus `json:"smart_switches,omitempty"`
	KernelBypass    KernelBypassStat             `json:"kernel_bypass"`
	CollectedAtUnix int64                        `json:"collected_at_unix"`
}

func defaultAddr(addr string) string {
	if strings.TrimSpace(addr) == "" {
		return DefaultClashAddr
	}
	return strings.TrimSpace(addr)
}

func httpClient() *http.Client {
	return &http.Client{Timeout: 2 * time.Second}
}

// Collect gathers one live telemetry snapshot from sing-box Clash API and nftables.
func Collect(ctx context.Context, clashAddr string) Snapshot {
	addr := defaultAddr(clashAddr)
	snap := Snapshot{
		ClashAddr:       addr,
		Connections:     []Connection{},
		KernelBypass:    collectNFTBypass(ctx),
		CollectedAtUnix: time.Now().Unix(),
	}

	client := httpClient()
	if conns, down, up, ok := fetchConnections(ctx, client, addr); ok {
		snap.Available = true
		snap.Connections = conns
		snap.DownloadTotal = down
		snap.UploadTotal = up
	}
	if proxies, ok := fetchProxies(ctx, client, addr); ok {
		snap.Available = true
		snap.Proxies = proxies
	}
	return snap
}

func fetchConnections(ctx context.Context, client *http.Client, addr string) ([]Connection, uint64, uint64, bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+addr+"/connections", nil)
	if err != nil {
		return nil, 0, 0, false
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, 0, false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, 0, 0, false
	}
	var raw struct {
		DownloadTotal uint64 `json:"downloadTotal"`
		UploadTotal   uint64 `json:"uploadTotal"`
		Connections   []struct {
			ID       string `json:"id"`
			Metadata struct {
				Network         string      `json:"network"`
				Type            string      `json:"type"`
				SourceIP        string      `json:"sourceIP"`
				SourcePort      json.Number `json:"sourcePort"`
				DestinationIP   string      `json:"destinationIP"`
				DestinationPort string      `json:"destinationPort"`
				Host            string      `json:"host"`
			} `json:"metadata"`
			Upload      uint64   `json:"upload"`
			Download    uint64   `json:"download"`
			Start       string   `json:"start"`
			Chains      []string `json:"chains"`
			Rule        string   `json:"rule"`
			RulePayload string   `json:"rulePayload"`
		} `json:"connections"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(&raw); err != nil {
		return nil, 0, 0, false
	}
	out := make([]Connection, 0, len(raw.Connections))
	for _, c := range raw.Connections {
		host := c.Metadata.Host
		if host == "" {
			host = c.Metadata.DestinationIP
		}
		out = append(out, Connection{
			ID:              c.ID,
			Host:            host,
			DestinationIP:   c.Metadata.DestinationIP,
			DestinationPort: c.Metadata.DestinationPort,
			SourceIP:        c.Metadata.SourceIP,
			SourcePort:      c.Metadata.SourcePort.String(),
			Network:         strings.ToUpper(c.Metadata.Network),
			Type:            c.Metadata.Type,
			Rule:            c.Rule,
			RulePayload:     c.RulePayload,
			Chains:          c.Chains,
			Upload:          c.Upload,
			Download:        c.Download,
			Start:           c.Start,
		})
	}
	return out, raw.DownloadTotal, raw.UploadTotal, true
}

func fetchProxies(ctx context.Context, client *http.Client, addr string) (map[string]Proxy, bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+addr+"/proxies", nil)
	if err != nil {
		return nil, false
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, false
	}
	var raw struct {
		Proxies map[string]struct {
			Name    string   `json:"name"`
			Type    string   `json:"type"`
			Now     string   `json:"now"`
			All     []string `json:"all"`
			History []struct {
				Delay int `json:"delay"`
			} `json:"history"`
		} `json:"proxies"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2<<20)).Decode(&raw); err != nil {
		return nil, false
	}
	out := make(map[string]Proxy, len(raw.Proxies))
	for k, p := range raw.Proxies {
		delay := 0
		if len(p.History) > 0 {
			delay = p.History[len(p.History)-1].Delay
		}
		name := p.Name
		if name == "" {
			name = k
		}
		out[k] = Proxy{
			Name:    name,
			Type:    p.Type,
			Now:     p.Now,
			All:     p.All,
			DelayMS: delay,
		}
	}
	return out, true
}

// CloseConnection closes one connection by ID, or all connections if id is empty.
func CloseConnection(ctx context.Context, clashAddr, id string) error {
	addr := defaultAddr(clashAddr)
	target := "http://" + addr + "/connections"
	if strings.TrimSpace(id) != "" {
		target += "/" + url.PathEscape(strings.TrimSpace(id))
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodDelete, target, nil)
	if err != nil {
		return err
	}
	resp, err := httpClient().Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("close connection HTTP %d", resp.StatusCode)
	}
	return nil
}

// SelectProxy switches the active member of a selector group via Clash API.
func SelectProxy(ctx context.Context, clashAddr, groupTag, targetTag string) error {
	groupTag = strings.TrimSpace(groupTag)
	targetTag = strings.TrimSpace(targetTag)
	if groupTag == "" || targetTag == "" {
		return errors.New("group and target tags are required")
	}
	addr := defaultAddr(clashAddr)
	body, err := json.Marshal(map[string]string{"name": targetTag})
	if err != nil {
		return err
	}
	target := "http://" + addr + "/proxies/" + url.PathEscape(groupTag)
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, target, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := httpClient().Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("select proxy HTTP %d", resp.StatusCode)
	}
	return nil
}

func normalizeDelayParams(probeURL string, timeout time.Duration) (string, time.Duration) {
	u := strings.TrimSpace(probeURL)
	if u == "" {
		u = DefaultDelayURL
	}
	if timeout <= 0 {
		timeout = DefaultDelayTimeout
	}
	return u, timeout
}

func fetchClashDelay(ctx context.Context, clashAddr, pathPrefix, tag, probeURL string, timeout time.Duration, out any) error {
	cleanTag := strings.TrimSpace(tag)
	if cleanTag == "" {
		return errors.New("proxy or group tag is required")
	}
	targetURL, wait := normalizeDelayParams(probeURL, timeout)
	addr := defaultAddr(clashAddr)
	query := url.Values{}
	query.Set("timeout", strconv.FormatInt(wait.Milliseconds(), 10))
	query.Set("url", targetURL)
	endpoint := "http://" + addr + pathPrefix + url.PathEscape(cleanTag) + "/delay?" + query.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return err
	}
	client := &http.Client{Timeout: wait + 2*time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errBody struct {
			Message string `json:"message"`
		}
		if json.Unmarshal(body, &errBody) == nil && strings.TrimSpace(errBody.Message) != "" {
			return fmt.Errorf("delay test HTTP %d: %s", resp.StatusCode, strings.TrimSpace(errBody.Message))
		}
		return fmt.Errorf("delay test HTTP %d", resp.StatusCode)
	}
	if err := json.Unmarshal(body, out); err != nil {
		return fmt.Errorf("decode delay test response: %w", err)
	}
	return nil
}

// TestProxyDelay measures HTTP latency in milliseconds for one Clash API proxy/outbound tag.
func TestProxyDelay(ctx context.Context, clashAddr, targetTag, probeURL string, timeout time.Duration) (int, error) {
	var parsed struct {
		Delay int `json:"delay"`
	}
	if err := fetchClashDelay(ctx, clashAddr, "/proxies/", targetTag, probeURL, timeout, &parsed); err != nil {
		return 0, err
	}
	return parsed.Delay, nil
}

// TestGroupDelay measures HTTP latencies in milliseconds for every member in a Clash API selector/urltest group.
func TestGroupDelay(ctx context.Context, clashAddr, groupTag, probeURL string, timeout time.Duration) (map[string]int, error) {
	parsed := map[string]int{}
	if err := fetchClashDelay(ctx, clashAddr, "/group/", groupTag, probeURL, timeout, &parsed); err != nil {
		return nil, err
	}
	return parsed, nil
}

func collectNFTBypass(ctx context.Context) KernelBypassStat {
	if runtime.GOOS != "linux" {
		return KernelBypassStat{}
	}
	out, err := exec.CommandContext(ctx, "nft", "-j", "list", "table", "inet", "steer").Output()
	if err != nil {
		return KernelBypassStat{}
	}
	return parseNFTBypassCounters(out)
}

func parseNFTBypassCounters(raw []byte) KernelBypassStat {
	var doc struct {
		NFTables []struct {
			Rule *struct {
				Chain string            `json:"chain"`
				Expr  []json.RawMessage `json:"expr"`
			} `json:"rule"`
		} `json:"nftables"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return KernelBypassStat{}
	}
	var stat KernelBypassStat
	stat.Available = true
	for _, item := range doc.NFTables {
		if item.Rule == nil {
			continue
		}
		if item.Rule.Chain != "bypass_prerouting" && item.Rule.Chain != "bypass_output" {
			continue
		}
		for _, expr := range item.Rule.Expr {
			var c struct {
				Counter *struct {
					Packets uint64 `json:"packets"`
					Bytes   uint64 `json:"bytes"`
				} `json:"counter"`
			}
			if json.Unmarshal(expr, &c) == nil && c.Counter != nil {
				stat.Packets += c.Counter.Packets
				stat.Bytes += c.Counter.Bytes
			}
		}
	}
	return stat
}

// RecentLogs returns up to maxLines recent steer/sing-box log lines.
func RecentLogs(ctx context.Context, maxLines int) []string {
	if maxLines <= 0 || maxLines > 500 {
		maxLines = 120
	}
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "linux":
		if _, err := exec.LookPath("journalctl"); err == nil {
			cmd = exec.CommandContext(ctx, "journalctl", "-u", "steer", "-u", "steerd", "-n", strconv.Itoa(maxLines), "--no-pager", "-o", "short-iso")
		} else if _, err := exec.LookPath("logread"); err == nil {
			cmd = exec.CommandContext(ctx, "logread", "-e", "steer", "-l", strconv.Itoa(maxLines))
		}
	case "darwin":
		cmd = exec.CommandContext(ctx, "tail", "-n", strconv.Itoa(maxLines), "/var/log/steer/steer.log")
	}
	if cmd == nil {
		return nil
	}
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	trimmed := strings.TrimSpace(string(out))
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "\n")
}
