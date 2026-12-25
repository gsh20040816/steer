// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	coreapply "github.com/steer-org/steer/go/internal/apply"
	"github.com/steer-org/steer/go/internal/compiler"
	"github.com/steer-org/steer/go/internal/generation"
	model "github.com/steer-org/steer/go/internal/intent"
	macosplatform "github.com/steer-org/steer/go/internal/platform/macos"
	"github.com/steer-org/steer/go/internal/smartswitch"
	"github.com/steer-org/steer/go/internal/subscription"
	"github.com/steer-org/steer/go/internal/telemetry"
)

var DefaultTunnelManager = NewTunnelManager()

type TunnelManager struct {
	mu              sync.Mutex
	paths           EnvironmentPaths
	platform        *NEPlatformInterface
	engine          *boxEngine
	smartSwitch     *smartswitch.Controller
	wgCancel        context.CancelFunc
	wgStatus        []macosplatform.WireGuardPeerStatus
	clashAddr       string
	activeRuntime   string
	activeConfigRaw []byte
	activeValue     model.Intent
	logs            *logBuffer
	lastError       string
}

func NewTunnelManager() *TunnelManager {
	return &TunnelManager{}
}

func (m *TunnelManager) Start(req TunnelStartRequest) OperationResponse {
	paths := req.Paths.Normalized()
	if paths.ConfigPath == "" || paths.RunDirectory == "" || paths.StateDirectory == "" {
		return errResp("tunnel start requires config_path, run_directory, and state_directory")
	}

	lock, err := acquireOperationLock(paths.RunDirectory)
	if err != nil {
		return errResp(err.Error())
	}
	defer lock.Close()

	m.mu.Lock()
	defer m.mu.Unlock()

	m.stopLocked()
	m.paths = paths
	m.logs = newLogBuffer(defaultLogRingCapacity, paths.LogPath)
	m.platform = NewNEPlatformInterface()

	if err := withNextExits(paths.StateDirectory, m.logs, func(pending nextExits) error {
		if err := m.activatePreparedOrSavedLocked(paths, req.CandidateDir, pending); err != nil {
			return err
		}
		m.engine.confirmExits(m.logs)
		return nil
	}); err != nil {
		m.lastError = err.Error()
		return errResp(err.Error())
	}

	status := readNERuntimeStatus(paths, true, "", m.wgStatus)
	return OperationResponse{
		OK:      true,
		Applied: true,
		Status:  &status,
	}
}

func (m *TunnelManager) commitReload(candidateDir string, unchangedHint bool) OperationResponse {
	m.mu.Lock()
	paths := m.paths
	m.mu.Unlock()
	if paths.RunDirectory == "" {
		return errResp("tunnel engine is not initialized")
	}

	lock, err := acquireOperationLock(paths.RunDirectory)
	if err != nil {
		return errResp(err.Error())
	}
	defer lock.Close()

	m.mu.Lock()
	defer m.mu.Unlock()

	if m.engine == nil || m.platform == nil {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp("tunnel engine is not running")
	}
	if strings.TrimSpace(candidateDir) == "" {
		return errResp("commit-reload requires candidate_dir")
	}

	rawIntent, err := os.ReadFile(filepath.Join(candidateDir, "intent.json"))
	if err != nil {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp(fmt.Sprintf("read candidate intent: %v", err))
	}
	value, err := model.DecodeJSON(strings.NewReader(string(rawIntent)))
	if err != nil {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp(fmt.Sprintf("decode candidate intent: %v", err))
	}
	rawSingBox, err := os.ReadFile(filepath.Join(candidateDir, "sing-box.json"))
	if err != nil {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp(fmt.Sprintf("read candidate sing-box.json: %v", err))
	}
	meta, err := readGenerationMetadata(candidateDir)
	if err != nil {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp(err.Error())
	}
	// Another save may have won the race while macOS installed the routes.
	// Reject stale candidates so the provider restores the previous settings.
	saved, _, loadErr := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
	if loadErr != nil || compiler.IntentDigest(saved) != meta.IntentDigest {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp("配置已变化，请重新应用最新版本")
	}
	var parsedSingBox map[string]any
	if err := json.Unmarshal(rawSingBox, &parsedSingBox); err != nil {
		removeUnpublishedCandidate(paths, candidateDir)
		return errResp(fmt.Sprintf("decode candidate sing-box.json: %v", err))
	}
	runtimeDigest := compiler.RuntimeDigest(value, parsedSingBox)

	candidate := generation.Candidate{Directory: candidateDir}
	restarted := false
	if unchangedHint && m.lastError == "" && m.activeRuntime == runtimeDigest {
		if err := publishNECandidate(paths.RunDirectory, candidate, meta); err != nil {
			removeUnpublishedCandidate(paths, candidateDir)
			return errResp(err.Error())
		}
		_ = pruneNEGenerations(paths.RunDirectory, candidateDir)
	} else {
		restarted = true
		if swapErr := m.swapBoxLocked(paths, value, parsedSingBox, rawSingBox, runtimeDigest, nil); swapErr != nil {
			removeUnpublishedCandidate(paths, candidateDir)
			res := coreapply.Result{
				OK:                  false,
				Error:               swapErr.Error(),
				CandidateGeneration: candidateDir,
				Restarted:           true,
				IntentDigest:        meta.IntentDigest,
				RuntimeDigest:       runtimeDigest,
			}
			_ = writeLastApplyRecord(paths.RunDirectory, res)
			stillRunning := m.engine != nil
			errCode := ""
			if !stillRunning {
				errCode = ErrorTunnelFatal
			}
			status := readNERuntimeStatus(paths, stillRunning, swapErr.Error(), m.wgStatus)
			return OperationResponse{
				ApplyResult: &res,
				Status:      &status,
				ErrorCode:   errCode,
				Error:       swapErr.Error(),
			}
		}
		if err := publishNECandidate(paths.RunDirectory, candidate, meta); err != nil {
			return errResp(err.Error())
		}
		_ = pruneNEGenerations(paths.RunDirectory, candidateDir)
	}

	res := coreapply.Result{
		OK:                  true,
		CandidateGeneration: candidateDir,
		Generation:          candidateDir,
		Activated:           true,
		Restarted:           restarted,
		IntentDigest:        meta.IntentDigest,
		RuntimeDigest:       runtimeDigest,
	}
	if err := writeLastApplyRecord(paths.RunDirectory, res); err != nil {
		return errResp(err.Error())
	}
	status := readNERuntimeStatus(paths, true, "", m.wgStatus)
	return OperationResponse{
		OK:          true,
		Applied:     true,
		ApplyResult: &res,
		Status:      &status,
	}
}

func (m *TunnelManager) failReload(candidateDir, errMsg string) OperationResponse {
	m.mu.Lock()
	paths := m.paths
	running := m.engine != nil
	wg := append([]macosplatform.WireGuardPeerStatus(nil), m.wgStatus...)
	m.mu.Unlock()
	if paths.RunDirectory == "" {
		return errResp(errMsg)
	}

	lock, err := acquireOperationLock(paths.RunDirectory)
	if err != nil {
		return errResp(err.Error())
	}
	defer lock.Close()

	removeUnpublishedCandidate(paths, candidateDir)

	var intentDigest, runtimeDigest string
	if value, _, loadErr := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved(); loadErr == nil {
		compiled := compiler.Compile(value, macosplatform.NewPlan(value).NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory))
		intentDigest = compiled.IntentDigest
		runtimeDigest = compiled.RuntimeDigest
	}
	res := coreapply.Result{
		OK:                  false,
		Error:               errMsg,
		CandidateGeneration: candidateDir,
		IntentDigest:        intentDigest,
		RuntimeDigest:       runtimeDigest,
	}
	_ = writeLastApplyRecord(paths.RunDirectory, res)
	status := readNERuntimeStatus(paths, running, "", wg)
	return OperationResponse{
		ApplyResult: &res,
		Status:      &status,
		Error:       errMsg,
	}
}

func (m *TunnelManager) Stop() OperationResponse {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.stopLocked()
	return OperationResponse{OK: true}
}

func (m *TunnelManager) UpdateDefaultInterface(name string, index int) {
	m.mu.Lock()
	plat := m.platform
	ctrl := m.smartSwitch
	m.mu.Unlock()
	changed := false
	if plat != nil {
		changed = plat.UpdateDefaultInterface(name, index)
	}
	if ctrl != nil && changed && name != "" && index > 0 {
		ctrl.Trigger("network-change", true)
	}
}

func (m *TunnelManager) HandleControl(req OperationRequest) OperationResponse {
	switch req.Operation {
	case "domain-live":
		return m.diagnoseDomain(req)
	case "loaded-configuration":
		return m.inspectLoadedConfiguration()
	case "commit-reload":
		return m.commitReload(req.CandidateDir, req.Unchanged)
	case "fail-reload":
		return m.failReload(req.CandidateDir, req.TunnelError)
	case "status":
		m.mu.Lock()
		paths := m.paths
		running := m.engine != nil
		lastErr := m.lastError
		wg := append([]macosplatform.WireGuardPeerStatus(nil), m.wgStatus...)
		m.mu.Unlock()
		status := readNERuntimeStatus(paths, running, lastErr, wg)
		return OperationResponse{OK: true, Status: &status}
	case "logs":
		m.mu.Lock()
		logs := m.logs
		logPath := m.paths.LogPath
		m.mu.Unlock()
		var lines []string
		if logs != nil {
			lines = logs.SnapshotOrTail(200)
		} else if logPath != "" {
			lines = readBoundedLogTail(logPath, 200)
		}
		return okPayload(map[string]string{"logs": strings.Join(lines, "\n")})
	case "clear-logs":
		m.mu.Lock()
		logs := m.logs
		logPath := m.paths.LogPath
		m.mu.Unlock()
		if logs != nil {
			logs.Clear()
		} else {
			clearLogFiles(logPath)
		}
		return okPayload(map[string]bool{"cleared": true})
	case "wireguard-probe":
		return m.probeTunnel(req)
	case "smart-switch-probe":
		return m.probeSmartSwitchLive(req)
	case "smart-switch-trigger":
		return m.triggerSmartSwitch(req.RouteID)
	case "telemetry", "close-connection", "select-proxy", "delay-test":
		return m.handleTelemetry(req)
	default:
		return errResp(fmt.Sprintf("unsupported tunnel control operation %q", req.Operation))
	}
}

func (m *TunnelManager) handleTelemetry(req OperationRequest) OperationResponse {
	m.mu.Lock()
	running := m.engine != nil
	clashAddr := m.clashAddr
	proxies := m.activeValue.LocalProxies
	paths := m.paths
	m.mu.Unlock()

	if !running || clashAddr == "" {
		if req.Operation == "telemetry" {
			empty := telemetry.Snapshot{
				Available:       false,
				Connections:     []telemetry.Connection{},
				CollectedAtUnix: time.Now().Unix(),
			}
			return OperationResponse{OK: true, Telemetry: &empty}
		}
		return errResp("Steer tunnel is not running")
	}

	timeout := defaultTelemetryTimeout
	if req.Operation == "delay-test" {
		wait := telemetry.DefaultDelayTimeout
		if req.TimeoutMS > 0 {
			wait = time.Duration(req.TimeoutMS) * time.Millisecond
		}
		timeout = wait + 3*time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	switch req.Operation {
	case "telemetry":
		snap := telemetry.Collect(ctx, clashAddr)
		// For mixed proxy connections the client socket ends at the local
		// listener. Keep this distinct from the final website's port.
		listeners := make(map[string]int, len(proxies))
		for _, p := range proxies {
			if p.Enabled {
				listeners[p.Protocol+"/"+compiler.LocalProxyInboundTag(p.ID)] = p.ListenPort
			}
		}
		for i, c := range snap.Connections {
			snap.Connections[i].ListenerPort = listeners[c.Type]
		}
		snap.SmartSwitches = m.smartSwitchSnapshot()
		return OperationResponse{OK: true, Telemetry: &snap}
	case "close-connection":
		if err := telemetry.CloseConnection(ctx, clashAddr, req.ConnectionID); err != nil {
			return errResp(err.Error())
		}
		return OperationResponse{OK: true}
	case "select-proxy":
		m.mu.Lock()
		isInternalAuto := m.isInternalSmartSwitchGroupLocked(req.Group)
		m.mu.Unlock()
		if isInternalAuto {
			return errResp("不能直接切换内部智能切换组，请操作外层出口组")
		}
		if err := telemetry.SelectProxy(ctx, clashAddr, req.Group, req.Target); err != nil {
			return errResp(err.Error())
		}
		m.notifySmartSwitchSelection(req.Group, req.Target)
		return OperationResponse{OK: true}
	case "delay-test":
		probeURL := ""
		if active := macosplatform.ReadActiveIntent(paths.BackendOptions()); active != nil && strings.TrimSpace(active.Main.ProbeProxyURL) != "" {
			probeURL = active.Main.ProbeProxyURL
		} else if saved, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Load(); err == nil {
			probeURL = saved.Main.ProbeProxyURL
		}
		wait := time.Duration(req.TimeoutMS) * time.Millisecond
		var delays map[string]int
		if group := strings.TrimSpace(req.Group); group != "" {
			res, err := telemetry.TestGroupDelay(ctx, clashAddr, group, probeURL, wait)
			if err != nil {
				return errResp(err.Error())
			}
			delays = res
		} else if target := strings.TrimSpace(req.Target); target != "" {
			delayMS, err := telemetry.TestProxyDelay(ctx, clashAddr, target, probeURL, wait)
			if err != nil {
				return errResp(err.Error())
			}
			delays = map[string]int{target: delayMS}
		} else {
			return errResp("delay-test requires group or target")
		}
		return okPayload(map[string]any{"delays": delays})
	default:
		return errResp("unsupported telemetry operation")
	}
}

func (m *TunnelManager) activatePreparedOrSavedLocked(paths EnvironmentPaths, candidateDir string, pending nextExits) error {
	if err := ensureDefaultConfigAndMigrate(paths); err != nil {
		return err
	}
	if candidateDir != "" {
		rawIntent, iErr := os.ReadFile(filepath.Join(candidateDir, "intent.json"))
		rawSingBox, sErr := os.ReadFile(filepath.Join(candidateDir, "sing-box.json"))
		meta, mErr := readGenerationMetadata(candidateDir)
		if iErr == nil && sErr == nil && mErr == nil {
			value, decErr := model.DecodeJSON(strings.NewReader(string(rawIntent)))
			var parsed map[string]any
			jErr := json.Unmarshal(rawSingBox, &parsed)
			if decErr == nil && jErr == nil {
				rtDigest := compiler.RuntimeDigest(value, parsed)
				if err := m.swapBoxLocked(paths, value, parsed, rawSingBox, rtDigest, pending.resolve(value)); err != nil {
					removeUnpublishedCandidate(paths, candidateDir)
					return err
				}
				if err := publishNECandidate(paths.RunDirectory, generation.Candidate{Directory: candidateDir}, meta); err != nil {
					return err
				}
				_ = pruneNEGenerations(paths.RunDirectory, candidateDir)
				return writeLastApplyRecord(paths.RunDirectory, coreapply.Result{
					OK:                  true,
					CandidateGeneration: candidateDir,
					Generation:          candidateDir,
					Activated:           true,
					Restarted:           true,
					IntentDigest:        meta.IntentDigest,
					RuntimeDigest:       rtDigest,
				})
			}
		}
	}

	rPaths := generationPaths(paths.RunDirectory, paths.StateDirectory)
	if current, value, err := rPaths.LoadCurrentIntent(); err == nil {
		genDir := filepath.Join(rPaths.GenerationsDirectory, current.Directory)
		if rawSingBox, readErr := os.ReadFile(filepath.Join(genDir, "sing-box.json")); readErr == nil {
			var parsed map[string]any
			if json.Unmarshal(rawSingBox, &parsed) == nil {
				rtDigest := compiler.RuntimeDigest(value, parsed)
				return m.swapBoxLocked(paths, value, parsed, rawSingBox, rtDigest, pending.resolve(value))
			}
		}
	}

	value, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
	if err != nil {
		return err
	}
	if !value.Main.Enabled {
		return fmt.Errorf("Steer configuration has enabled=false")
	}
	prep, err := prepareNECandidate(paths, value)
	if err != nil {
		return err
	}
	rawSingBox, err := os.ReadFile(filepath.Join(prep.candidate.Directory, "sing-box.json"))
	if err != nil {
		removeUnpublishedCandidate(paths, prep.candidate.Directory)
		return err
	}
	var parsed map[string]any
	if err := json.Unmarshal(rawSingBox, &parsed); err != nil {
		removeUnpublishedCandidate(paths, prep.candidate.Directory)
		return err
	}
	if err := m.swapBoxLocked(paths, value, parsed, rawSingBox, prep.compiled.RuntimeDigest, pending.resolve(value)); err != nil {
		removeUnpublishedCandidate(paths, prep.candidate.Directory)
		return err
	}
	if err := publishNECandidate(paths.RunDirectory, prep.candidate, prep.meta); err != nil {
		return err
	}
	_ = pruneNEGenerations(paths.RunDirectory, prep.candidate.Directory)
	return writeLastApplyRecord(paths.RunDirectory, coreapply.Result{
		OK:                  true,
		CandidateGeneration: prep.candidate.Directory,
		Generation:          prep.candidate.Directory,
		Activated:           true,
		Restarted:           true,
		IntentDigest:        prep.meta.IntentDigest,
		RuntimeDigest:       prep.compiled.RuntimeDigest,
	})
}

func buildRuntimeSingBoxBytes(paths EnvironmentPaths, value model.Intent, doc map[string]any) (string, []byte, []macosplatform.WireGuardPeerStatus, error) {
	if directID := findEnabledDirectRouteID(value); directID != "" {
		macosplatform.InjectNECaptiveAndLocalRules(doc, compiler.RouteOutboundTag(directID))
	}
	cache := loadWireGuardCache(paths.RunDirectory)
	wgPeers, _ := resolveWireGuardEndpoints(context.Background(), doc, cache, nil)
	clashAddr, finalBytes, err := overrideClashAPIAddress(doc)
	if err != nil {
		return "", nil, nil, err
	}
	return clashAddr, finalBytes, wgPeers, nil
}

func (m *TunnelManager) restorePreviousEngineLocked(paths EnvironmentPaths, prevValue model.Intent, prevRaw []byte, prevRuntime string) bool {
	if len(prevRaw) == 0 {
		return false
	}
	var rbDoc map[string]any
	if json.Unmarshal(prevRaw, &rbDoc) != nil {
		return false
	}
	rbClash, rbBytes, rbWG, err := buildRuntimeSingBoxBytes(paths, prevValue, rbDoc)
	if err != nil {
		return false
	}
	rbEngine, err := startSingBoxEngine(rbBytes, paths.StateDirectory, m.platform, m.logs)
	if err != nil {
		return false
	}
	m.engine = rbEngine
	m.clashAddr = rbClash
	m.activeRuntime = prevRuntime
	m.activeConfigRaw = prevRaw
	m.activeValue = prevValue
	m.wgStatus = rbWG
	m.lastError = ""
	return true
}

func (m *TunnelManager) swapBoxLocked(
	paths EnvironmentPaths,
	value model.Intent,
	parsedDoc map[string]any,
	rawSingBox []byte,
	runtimeDigest string,
	initialExits map[string]string,
) error {
	prevRaw := append([]byte(nil), m.activeConfigRaw...)
	prevValue := m.activeValue
	prevRuntime := m.activeRuntime

	m.stopSmartSwitchLocked()
	if m.wgCancel != nil {
		m.wgCancel()
		m.wgCancel = nil
	}
	// Close the previous instance before selecting the loopback Clash API port
	// so 127.0.0.1:9099 is already free rather than alternating ports.
	m.engine.Close()
	m.engine = nil

	clashAddr, finalBytes, wgPeers, err := buildRuntimeSingBoxBytes(paths, value, parsedDoc)
	if err != nil {
		if m.restorePreviousEngineLocked(paths, prevValue, prevRaw, prevRuntime) {
			m.startWireGuardMonitorIfNeededLocked(paths, prevValue, prevRaw, m.wgStatus)
			m.startSmartSwitchIfNeededLocked(prevValue)
			return err
		}
		m.clashAddr = ""
		m.lastError = err.Error()
		return err
	}

	engine, startErr := startSingBoxWithExits(finalBytes, paths.StateDirectory, m.platform, m.logs, initialExits)
	if startErr != nil {
		if m.restorePreviousEngineLocked(paths, prevValue, prevRaw, prevRuntime) {
			m.startWireGuardMonitorIfNeededLocked(paths, prevValue, prevRaw, m.wgStatus)
			m.startSmartSwitchIfNeededLocked(prevValue)
			return startErr
		}
		m.clashAddr = ""
		m.lastError = startErr.Error()
		return startErr
	}

	m.engine = engine
	m.clashAddr = clashAddr
	m.activeRuntime = runtimeDigest
	m.activeConfigRaw = append([]byte(nil), rawSingBox...)
	m.activeValue = value
	m.wgStatus = wgPeers
	m.lastError = ""
	m.startWireGuardMonitorIfNeededLocked(paths, value, rawSingBox, wgPeers)
	m.startSmartSwitchIfNeededLocked(value)
	return nil
}

func (m *TunnelManager) startWireGuardMonitorIfNeededLocked(
	paths EnvironmentPaths,
	value model.Intent,
	rawSingBox []byte,
	wgPeers []macosplatform.WireGuardPeerStatus,
) {
	if len(wgPeers) == 0 {
		return
	}
	wgCtx, wgCancel := context.WithCancel(context.Background())
	m.wgCancel = wgCancel
	directTag := ""
	if directID := findEnabledDirectRouteID(value); directID != "" {
		directTag = compiler.RouteOutboundTag(directID)
	}
	go m.monitorWireGuardEndpoints(wgCtx, paths, value.Bootstrap, append([]byte(nil), rawSingBox...), directTag)
}

func anySubscriptionUpdateDue(paths EnvironmentPaths) bool {
	saved, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Load()
	if err != nil {
		return false
	}
	statuses := subscription.Statuses(saved, paths.StateDirectory)
	fetchedByID := make(map[string]time.Time, len(statuses))
	for _, st := range statuses {
		if st.LastSuccess != nil {
			fetchedByID[st.ID] = *st.LastSuccess
		}
	}
	now := time.Now().UTC()
	for _, sub := range saved.Subscriptions {
		if !sub.SyncEnabled() || sub.UpdateInterval == "" {
			continue
		}
		if due, dueErr := subscription.AutomaticUpdateDue(sub.UpdateInterval, fetchedByID[sub.ID], now); dueErr == nil && due {
			return true
		}
	}
	return false
}

func (m *TunnelManager) stopLocked() {
	m.stopSmartSwitchLocked()
	if m.wgCancel != nil {
		m.wgCancel()
		m.wgCancel = nil
	}
	m.engine.Close()
	m.engine = nil
	if m.logs != nil {
		m.logs.Close()
		m.logs = nil
	}
	m.clashAddr = ""
	m.wgStatus = nil
	m.activeConfigRaw = nil
}

func loadWireGuardCache(runDir string) map[string]string {
	cache := map[string]string{}
	if raw, err := os.ReadFile(filepath.Join(runDir, "wireguard-endpoints.json")); err == nil && len(raw) <= 1<<20 {
		_ = json.Unmarshal(raw, &cache)
	}
	return cache
}

// resolveWireGuardEndpoints resolves or applies cached WireGuard peer domain
// addresses in-place. When resolver is nil, only existing cache entries are applied.
func resolveWireGuardEndpoints(
	ctx context.Context,
	doc map[string]any,
	cache map[string]string,
	resolver *net.Resolver,
) ([]macosplatform.WireGuardPeerStatus, bool) {
	changed := false
	var statuses []macosplatform.WireGuardPeerStatus
	endpoints, _ := doc["endpoints"].([]any)
	for _, rawEP := range endpoints {
		ep, _ := rawEP.(map[string]any)
		if ep["type"] != "wireguard" {
			continue
		}
		tag, _ := ep["tag"].(string)
		resMap, _ := ep["domain_resolver"].(map[string]any)
		strategy, _ := resMap["strategy"].(string)
		peers, _ := ep["peers"].([]any)
		for _, rawPeer := range peers {
			p, _ := rawPeer.(map[string]any)
			host, _ := p["address"].(string)
			if host == "" {
				continue
			}
			st := macosplatform.WireGuardPeerStatus{
				Tunnel:    tag,
				Server:    host,
				CheckedAt: time.Now().UTC(),
			}
			if ip, err := netip.ParseAddr(host); err == nil {
				st.Address = ip.String()
				statuses = append(statuses, st)
				continue
			}

			cacheKey := fmt.Sprintf("%s|%s|%v|%v", tag, host, p["port"], p["public_key"])
			currentIP := cache[cacheKey]
			if resolver == nil {
				if cached, err := netip.ParseAddr(currentIP); err == nil &&
					(strategy != "ipv4_only" || cached.Is4()) &&
					(strategy != "ipv6_only" || cached.Is6()) {
					p["address"] = cached.String()
					st.Address = cached.String()
				}
				statuses = append(statuses, st)
				continue
			}

			network := "ip"
			if strategy == "ipv4_only" {
				network = "ip4"
			} else if strategy == "ipv6_only" {
				network = "ip6"
			}
			lookupCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
			addrs, err := resolver.LookupNetIP(lookupCtx, network, host)
			cancel()
			if err != nil || len(addrs) == 0 {
				st.Address = currentIP
				st.Error = "Endpoint DNS lookup failed; keeping previous address"
				if currentIP != "" {
					p["address"] = currentIP
				}
				statuses = append(statuses, st)
				continue
			}
			chosen := pickWireGuardAddr(addrs, currentIP, strategy)
			if chosen == "" {
				st.Address = currentIP
				st.Error = "Endpoint has no usable DNS address"
				statuses = append(statuses, st)
				continue
			}
			st.Address = chosen
			p["address"] = chosen
			if chosen != currentIP {
				cache[cacheKey] = chosen
				changed = true
			}
			statuses = append(statuses, st)
		}
	}
	return statuses, changed
}

func (m *TunnelManager) monitorWireGuardEndpoints(ctx context.Context, paths EnvironmentPaths, bootstrap model.Bootstrap, baseRaw []byte, directTag string) {
	dnsTarget := net.JoinHostPort(bootstrap.Server, fmt.Sprintf("%d", bootstrap.ServerPort))
	proto := bootstrap.Protocol
	if proto == "" {
		proto = "udp"
	}
	resolver := &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{Timeout: 3 * time.Second}).DialContext(ctx, proto, dnsTarget)
		},
	}

	timer := time.NewTimer(10 * time.Second)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			m.refreshWireGuardOnce(ctx, paths, resolver, baseRaw, directTag)
			timer.Reset(60 * time.Second)
		}
	}
}

func (m *TunnelManager) refreshWireGuardOnce(ctx context.Context, paths EnvironmentPaths, resolver *net.Resolver, baseRaw []byte, directTag string) {
	var doc map[string]any
	if err := json.Unmarshal(baseRaw, &doc); err != nil {
		return
	}
	if directTag != "" {
		macosplatform.InjectNECaptiveAndLocalRules(doc, directTag)
	}
	cache := loadWireGuardCache(paths.RunDirectory)
	nextStatuses, changed := resolveWireGuardEndpoints(ctx, doc, cache, resolver)

	m.mu.Lock()
	defer m.mu.Unlock()
	if ctx.Err() != nil || m.engine == nil {
		return
	}
	if !changed {
		m.wgStatus = nextStatuses
		return
	}

	prevRaw := append([]byte(nil), m.activeConfigRaw...)
	prevValue := m.activeValue
	prevRuntime := m.activeRuntime

	m.stopSmartSwitchLocked()
	m.engine.Close()
	m.engine = nil

	clashAddr, finalBytes, err := overrideClashAPIAddress(doc)
	if err != nil {
		if m.restorePreviousEngineLocked(paths, prevValue, prevRaw, prevRuntime) {
			m.startSmartSwitchIfNeededLocked(prevValue)
		}
		return
	}
	engine, err := startSingBoxEngine(finalBytes, paths.StateDirectory, m.platform, m.logs)
	if err != nil {
		if m.restorePreviousEngineLocked(paths, prevValue, prevRaw, prevRuntime) {
			m.startSmartSwitchIfNeededLocked(prevValue)
		} else {
			m.clashAddr = ""
			m.lastError = err.Error()
		}
		return
	}

	m.engine = engine
	m.clashAddr = clashAddr
	m.wgStatus = nextStatuses
	m.lastError = ""
	m.startSmartSwitchIfNeededLocked(prevValue)
	if encodedCache, cErr := json.Marshal(cache); cErr == nil {
		_ = atomicWriteFile(filepath.Join(paths.RunDirectory, "wireguard-endpoints.json"), encodedCache, 0o600)
	}
}

func pickWireGuardAddr(addrs []netip.Addr, current, strategy string) string {
	for _, ip := range addrs {
		if ip.Unmap().String() == current {
			return current
		}
	}
	for _, ip := range addrs {
		u := ip.Unmap()
		if (strategy == "prefer_ipv6" && u.Is6()) || (strategy != "prefer_ipv6" && u.Is4()) {
			return u.String()
		}
	}
	if len(addrs) > 0 {
		return addrs[0].Unmap().String()
	}
	return ""
}

func tailLines(raw string, limit int) []string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	lines := strings.Split(trimmed, "\n")
	if limit > 0 && len(lines) > limit {
		lines = lines[len(lines)-limit:]
	}
	return lines
}
