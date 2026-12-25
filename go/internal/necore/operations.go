// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/sagernet/sing-box/adapter"
	M "github.com/sagernet/sing/common/metadata"
	coreapply "github.com/steer-org/steer/go/internal/apply"
	"github.com/steer-org/steer/go/internal/compiler"
	"github.com/steer-org/steer/go/internal/generation"
	"github.com/steer-org/steer/go/internal/geodata"
	model "github.com/steer-org/steer/go/internal/intent"
	macosplatform "github.com/steer-org/steer/go/internal/platform/macos"
	"github.com/steer-org/steer/go/internal/probe"
	"github.com/steer-org/steer/go/internal/subscription"
	"github.com/steer-org/steer/go/internal/uistate"
	"github.com/steer-org/steer/go/internal/wireguard"
)

var neRuntimeFiles = []generation.RuntimeFile{{Name: "platform.json"}, {Name: "local-rules.json"}}

// LegacyLaunchDaemonArtifactPaths is the single canonical list of system paths
// left behind by the <= 0.15.8 LaunchDaemon runtime.
var LegacyLaunchDaemonArtifactPaths = []string{
	"/Library/LaunchDaemons/com.steer.steer.plist",
	"/Library/LaunchDaemons/com.steer.steer.control.plist",
	"/Library/LaunchDaemons/com.steer.steer.subscription.plist",
	"/usr/local/libexec/steer/steer-macos",
	"/usr/local/libexec/steer/sing-box",
	"/var/run/steer/control.sock",
}

type neUILifecycleState struct {
	Saved        uistate.IntentState  `json:"saved"`
	Active       macosplatform.Status `json:"active"`
	PendingApply bool                 `json:"pending_apply"`
}

func InvokeJSON(rawRequest string) string {
	var req OperationRequest
	if err := json.Unmarshal([]byte(rawRequest), &req); err != nil {
		return encodeResponse(errResp("decode operation request: " + err.Error()))
	}
	return encodeResponse(HandleOperation(context.Background(), req))
}

func InvokeTunnelStartJSON(rawRequest string) string {
	var req TunnelStartRequest
	if err := json.Unmarshal([]byte(rawRequest), &req); err != nil {
		return encodeResponse(errResp("decode tunnel start request: " + err.Error()))
	}
	return encodeResponse(DefaultTunnelManager.Start(req))
}

func InvokeTunnelStopJSON() string {
	return encodeResponse(DefaultTunnelManager.Stop())
}

func InvokeTunnelControlJSON(rawRequest string) string {
	var req OperationRequest
	if err := json.Unmarshal([]byte(rawRequest), &req); err != nil {
		return encodeResponse(errResp("decode tunnel control request: " + err.Error()))
	}
	return encodeResponse(DefaultTunnelManager.HandleControl(req))
}

func encodeResponse(resp OperationResponse) string {
	if resp.SchemaVersion == 0 {
		resp.SchemaVersion = SchemaVersion
	}
	encoded, err := json.Marshal(resp)
	if err != nil {
		return `{"schema_version":1,"ok":false,"error":"marshal response failed"}`
	}
	return string(encoded)
}

func errResp(msg string) OperationResponse {
	return OperationResponse{Error: msg}
}

func okPayload(v any) OperationResponse {
	raw, err := json.Marshal(v)
	if err != nil {
		return errResp(err.Error())
	}
	return OperationResponse{OK: true, Payload: raw}
}

func HandleOperation(ctx context.Context, req OperationRequest) OperationResponse {
	paths := req.Paths.Normalized()

	switch req.Operation {
	case "versions":
		return handleVersions(paths)
	case "parse-wireguard":
		return handleParseWireGuard(req.Document)
	case "parse-nodes":
		return handleParseNodes(req.Document)
	case "export-node":
		return handleExportNode(req.Document)
	case "geo-catalog":
		return handleGeoCatalog(paths, req.Kind)
	case "ip-regions":
		return lookupIPRegions(paths, req.Addresses)
	case "database-status":
		return databaseStatus(paths, req.Kind)
	case "database-install":
		return installDatabase(paths, req.Kind, req.DownloadPath)
	case "domain-preview":
		return previewDomain(ctx, paths, req)
	case "domain-system":
		return querySystem(ctx, req.Target)
	case "node-resolve":
		return resolveNode(ctx, paths.ConfigPath, req.Target)
	case "smart-switch-probe":
		return handleOfflineSmartSwitchProbe(ctx, req.Document)
	case "preview-configuration":
		return previewConfiguration(paths, req.Document)
	case "validate":
		return handleValidate(paths, req.Document)
	case "logs":
		return handleLogsFile(paths)
	case "clear-logs":
		clearLogFiles(paths.LogPath)
		return okPayload(map[string]bool{"cleared": true})
	case "has-legacy-launchdaemon":
		return okPayload(map[string]bool{"present": hasLegacyLaunchDaemons(paths.LegacySupportDirectory)})
	}

	if paths.ConfigPath == "" || paths.StateDirectory == "" || paths.RunDirectory == "" {
		return errResp("config_path, state_directory, and run_directory are required")
	}

	if configNeedsInitialization(paths) {
		initLock, initErr := acquireOperationLock(paths.RunDirectory)
		if initErr != nil {
			return errResp(initErr.Error())
		}
		seedErr := ensureDefaultConfigAndMigrate(paths)
		_ = initLock.Close()
		if seedErr != nil {
			return errResp(seedErr.Error())
		}
	}

	switch req.Operation {
	case "load-config":
		return handleLoadConfig(paths)
	case "start-network-settings":
		// Another client can move its proxy to a different port and still
		// conflict with our virtual interface. Only check exact local IPs.
		addrs, err := net.InterfaceAddrs()
		if err != nil {
			return errResp("无法检查本机隧道地址，Steer 未接管网络")
		}
		if err := checkColdStart(paths, req.CandidateDir, addrs); err != nil {
			return errResp(err.Error())
		}
		return handleNetworkSettings(paths, req.CandidateDir)
	case "network-settings":
		return handleNetworkSettings(paths, req.CandidateDir)
	case "status":
		st := readNERuntimeStatus(paths, req.TunnelConnected, req.TunnelError, nil)
		return OperationResponse{OK: true, Status: &st}
	case "state":
		return okPayload(readNEUIState(paths, req.TunnelConnected, req.TunnelError))
	case "diff":
		return handleDiff(paths, req.Document)
	case "diagnostics":
		return okPayload(macosplatform.ReadDiagnostics(paths.ConfigPath, paths.BackendOptions()))
	case "probe-results":
		return okPayload(macosplatform.ReadLatestProbeResults(paths.ConfigPath, paths.BackendOptions()))
	case "probe":
		return handleProbe(ctx, paths, req)
	case "subscription-status", "subscription-nodes":
		return handleSubscription(ctx, paths, req)
	case "subscription-due":
		return okPayload(anySubscriptionUpdateDue(paths))
	}

	lock, err := acquireOperationLock(paths.RunDirectory)
	if err != nil {
		return errResp(err.Error())
	}
	defer lock.Close()

	switch req.Operation {
	case "save":
		return handleSaveOrPrepare(paths, req.Document, req.ExpectedRevision, false, false)
	case "prepare-apply":
		return handleSaveOrPrepare(paths, req.Document, req.ExpectedRevision, true, req.TunnelConnected)
	case "prepare-set-enabled":
		if req.Enabled == nil {
			return errResp("prepare-set-enabled requires enabled")
		}
		return handlePrepareSetEnabled(paths, *req.Enabled)
	case "record-apply":
		return handleRecordApply(paths, req)
	case "prepare-provider":
		// Rebuild from the typed intent in the provider's private container.
		// Never run a client-supplied sing-box document or accept a client path.
		value, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
		if err != nil {
			return errResp("配置已变化，请重新应用最新版本")
		}
		if req.Enabled != nil && *req.Enabled && !value.Main.Enabled {
			// System On-Demand cold boot activates the user's validated snapshot
			// even if the app last saved enabled=false while disconnected.
			value.Main.Enabled = true
		}
		if !value.Main.Enabled || compiler.IntentDigest(value) != req.ExpectedRevision {
			return errResp("配置已变化，请重新应用最新版本")
		}
		if !macosplatform.ValidateWithGeoDataDirectory(value, paths.GeoDataDirectory).OK {
			return errResp("系统扩展配置校验失败")
		}
		prep, err := prepareNECandidate(paths, value)
		if err != nil {
			return errResp("系统扩展配置编译失败：" + err.Error())
		}
		return OperationResponse{
			OK: true,
			Prepare: &PreparePayload{
				Enabled:             true,
				CandidateGeneration: prep.candidate.Directory,
				Unchanged:           prep.unchanged,
				IntentDigest:        prep.meta.IntentDigest,
				RuntimeDigest:       prep.compiled.RuntimeDigest,
				NetworkSettings:     &prep.settings,
			},
		}
	case "prepare-ondemand":
		// Read-only digest and route-plan check for macOS On-Demand sync without
		// mutating the saved enabled flag on disk.
		value, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
		if err != nil {
			return errResp("读取已保存配置失败：" + err.Error())
		}
		value.Main.Enabled = true
		validation := macosplatform.ValidateWithGeoDataDirectory(value, paths.GeoDataDirectory)
		if !validation.OK {
			return OperationResponse{
				OK:         false,
				Validation: &validation,
				Error:      "当前已保存配置未通过校验，无法启用自动启停",
			}
		}
		settings, err := macosplatform.NewPlan(value).NetworkSettings()
		if err != nil {
			return errResp("生成网络路由计划失败：" + err.Error())
		}
		return OperationResponse{
			OK:         true,
			Validation: &validation,
			Prepare: &PreparePayload{
				Enabled:         true,
				IntentDigest:    compiler.IntentDigest(value),
				NetworkSettings: &settings,
			},
		}
	case "prepare-refreshed":
		return prepareSubscriptionReload(paths, readNERuntimeStatus(paths, true, "", nil).RuntimeDigest, req.TunnelConnected)
	case "subscription-fetch", "subscription-update", "subscription-file", "subscription-clean", "subscription-node-set":
		return handleSubscription(ctx, paths, req)
	default:
		return errResp(fmt.Sprintf("unsupported operation %q", req.Operation))
	}
}

func configNeedsInitialization(paths EnvironmentPaths) bool {
	if _, err := os.Stat(paths.ConfigPath); os.IsNotExist(err) {
		return true
	}
	return macosplatform.NeedsMigration(paths.ConfigPath)
}

func handleVersions(paths EnvironmentPaths) OperationResponse {
	geoVersion := "—"
	var ruleCount *int
	if paths.GeoDataDirectory != "" {
		if manifest, err := geodata.ReadManifest(paths.GeoDataDirectory); err == nil {
			if manifest.Upstream.Version != "" {
				geoVersion = manifest.Upstream.Version
			}
			count := len(manifest.Rules)
			ruleCount = &count
		}
	}
	return okPayload(struct {
		Helper       string   `json:"helper"`
		SingBox      string   `json:"sing_box"`
		SingBoxTags  []string `json:"sing_box_tags"`
		GeoVersion   string   `json:"geo_version"`
		GeoRuleCount *int     `json:"geo_rule_count,omitempty"`
	}{
		Helper:       SteerVersion,
		SingBox:      "sing-box " + SingBoxVersion(),
		SingBoxTags:  EmbeddedSingBoxTags(),
		GeoVersion:   geoVersion,
		GeoRuleCount: ruleCount,
	})
}

func handleParseWireGuard(doc string) OperationResponse {
	parsed, err := wireguard.Parse(strings.NewReader(doc))
	if err != nil {
		return errResp(err.Error())
	}
	return okPayload(parsed)
}

func handleParseNodes(doc string) OperationResponse {
	parsed := subscription.ParseList(doc)
	if len(parsed.Nodes) == 0 {
		return errResp(fmt.Sprintf("node import contained no valid nodes (%d skipped)", parsed.Skipped))
	}
	return okPayload(struct {
		Nodes          []model.Node                 `json:"nodes"`
		Skipped        int                          `json:"skipped"`
		SkippedReasons []subscription.SkippedReason `json:"skipped_reasons,omitempty"`
	}{
		Nodes:          parsed.Nodes,
		Skipped:        parsed.Skipped,
		SkippedReasons: parsed.SkippedReasons,
	})
}

func handleExportNode(doc string) OperationResponse {
	dec := json.NewDecoder(strings.NewReader(doc))
	dec.DisallowUnknownFields()
	var node model.Node
	if err := dec.Decode(&node); err != nil {
		return errResp(fmt.Sprintf("decode node export: %v", err))
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return errResp("decode node export: trailing value")
	}
	uri, err := subscription.EncodeURI(node)
	if err != nil {
		return errResp(fmt.Sprintf("export node: %v", err))
	}
	return okPayload(map[string]string{"uri": uri})
}

func handleGeoCatalog(paths EnvironmentPaths, kind string) OperationResponse {
	names, err := geodata.Catalog(paths.GeoDataDirectory, kind)
	if err != nil {
		return errResp(err.Error())
	}
	return okPayload(struct {
		Kind  string   `json:"kind"`
		Names []string `json:"names"`
	}{Kind: kind, Names: names})
}

func handleValidate(paths EnvironmentPaths, doc string) OperationResponse {
	config, err := model.DecodeJSON(strings.NewReader(doc))
	if err != nil {
		val := model.Validation{
			OK: false,
			Errors: []model.Issue{{
				Code:       "JSON_DECODE_FAILED",
				ObjectType: "steer",
				Message:    err.Error(),
			}},
			Warnings:      []model.Issue{},
			WarningGroups: []model.WarningGroup{},
		}
		return OperationResponse{OK: true, Validation: &val}
	}
	config, _ = subscription.PruneOrphanPolicyObjects(config)
	value := config
	if paths.StateDirectory != "" {
		completed, compErr := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Complete(config)
		var valErr macosplatform.ValidationError
		if errors.As(compErr, &valErr) {
			return OperationResponse{OK: true, Validation: &valErr.Validation}
		}
		if compErr != nil {
			return errResp(compErr.Error())
		}
		value = completed
	}
	validation := macosplatform.ValidateWithGeoDataDirectory(value, paths.GeoDataDirectory)
	return OperationResponse{OK: true, Validation: &validation}
}

func handleLogsFile(paths EnvironmentPaths) OperationResponse {
	var text string
	if paths.LogPath != "" {
		if lines := readBoundedLogTail(paths.LogPath, 200); len(lines) > 0 {
			text = "== tunnel.log ==\n" + strings.Join(lines, "\n")
		}
	}
	return okPayload(map[string]string{"logs": text})
}

func handleLoadConfig(paths EnvironmentPaths) OperationResponse {
	content, err := os.ReadFile(paths.ConfigPath)
	if err != nil {
		return errResp(fmt.Sprintf("read configuration: %v", err))
	}
	rev := computeRevision(content)
	resp := okPayload(struct {
		Document string `json:"document"`
		Revision string `json:"revision"`
	}{
		Document: string(content),
		Revision: rev,
	})
	resp.Revision = rev
	return resp
}

func handleSaveOrPrepare(paths EnvironmentPaths, rawDoc, expectedRevision string, prepare, tunnelConnected bool) OperationResponse {
	if len(rawDoc) == 0 || len(rawDoc) > maxDocumentBytes {
		return errResp("canonical configuration is empty or exceeds the size limit")
	}
	if expectedRevision == "" {
		return OperationResponse{
			ErrorCode: ErrorRevisionRequired,
			Error:     "expected Saved configuration revision is required",
		}
	}
	existing, err := os.ReadFile(paths.ConfigPath)
	if err != nil {
		return errResp(fmt.Sprintf("read current Saved configuration: %v", err))
	}
	currentRev := computeRevision(existing)
	if currentRev != expectedRevision {
		return OperationResponse{
			Revision:  currentRev,
			ErrorCode: ErrorRevisionConflict,
			Error:     "configuration revision conflict",
		}
	}

	normalized := normalizeDocument([]byte(rawDoc))
	config, err := model.DecodeJSON(bytes.NewReader(normalized))
	if err != nil {
		return errResp("decode canonical configuration: " + err.Error())
	}
	if prepare && tunnelConnected && !config.Main.Enabled {
		// An On-Demand-booted tunnel can be live while config.json still has enabled=false.
		// Applying edits while connected must reload the live tunnel rather than tear it down.
		config.Main.Enabled = true
		var encoded bytes.Buffer
		if err := model.EncodeJSON(&encoded, config); err != nil {
			return errResp(err.Error())
		}
		normalized = normalizeDocument(encoded.Bytes())
	}
	return persistAndMaybePrepare(paths, config, normalized, prepare)
}

func handlePrepareSetEnabled(paths EnvironmentPaths, enabled bool) OperationResponse {
	content, err := os.ReadFile(paths.ConfigPath)
	if err != nil {
		return errResp(fmt.Sprintf("read current Saved configuration: %v", err))
	}
	config, err := model.DecodeJSON(bytes.NewReader(content))
	if err != nil {
		return errResp("decode canonical configuration: " + err.Error())
	}
	config.Main.Enabled = enabled
	var encoded bytes.Buffer
	if err := model.EncodeJSON(&encoded, config); err != nil {
		return errResp(err.Error())
	}
	docBytes := normalizeDocument(encoded.Bytes())
	out := persistAndMaybePrepare(paths, config, docBytes, true)
	if out.Prepare != nil {
		out.Prepare.ConfigDocument = string(docBytes)
	} else if out.Saved {
		out.Prepare = &PreparePayload{
			Enabled:        enabled,
			ConfigDocument: string(docBytes),
		}
	}
	return out
}

func persistAndMaybePrepare(paths EnvironmentPaths, config model.Intent, document []byte, prepare bool) OperationResponse {
	if pruned, changed := subscription.PruneOrphanPolicyObjects(config); changed {
		config = pruned
		var encoded bytes.Buffer
		if err := model.EncodeJSON(&encoded, config); err != nil {
			return errResp(err.Error())
		}
		document = normalizeDocument(encoded.Bytes())
	}
	store := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory)
	value, err := store.Complete(config)
	var valErr macosplatform.ValidationError
	if errors.As(err, &valErr) {
		return OperationResponse{
			Validation: &valErr.Validation,
			Error:      fmt.Sprintf("canonical configuration has %d validation error(s)", len(valErr.Validation.Errors)),
		}
	}
	if err != nil {
		return errResp(err.Error())
	}
	validation := macosplatform.ValidateWithGeoDataDirectory(value, paths.GeoDataDirectory)
	if !validation.OK {
		return OperationResponse{
			Validation: &validation,
			Error:      fmt.Sprintf("canonical configuration has %d validation error(s)", len(validation.Errors)),
		}
	}

	if err := atomicWriteFile(paths.ConfigPath, document, 0o600); err != nil {
		return errResp(fmt.Sprintf("write canonical configuration: %v", err))
	}
	_ = store.RemoveOrphanNodes(config)
	rev := computeRevision(document)

	if !prepare {
		return OperationResponse{
			OK:         true,
			Saved:      true,
			Revision:   rev,
			Validation: &validation,
		}
	}

	if !value.Main.Enabled {
		compiled := compiler.Compile(value, macosplatform.NewPlan(value).NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory))
		return OperationResponse{
			OK:         true,
			Saved:      true,
			Revision:   rev,
			Validation: &validation,
			Prepare: &PreparePayload{
				Enabled:       false,
				IntentDigest:  compiled.IntentDigest,
				RuntimeDigest: compiled.RuntimeDigest,
			},
		}
	}

	prep, err := prepareNECandidate(paths, value)
	if err != nil {
		res := coreapply.Result{
			OK:           false,
			Error:        err.Error(),
			IntentDigest: compiler.IntentDigest(value),
		}
		_ = writeLastApplyRecord(paths.RunDirectory, res)
		return OperationResponse{
			Saved:       true,
			Revision:    rev,
			Validation:  &validation,
			ApplyResult: &res,
			Error:       err.Error(),
		}
	}
	return OperationResponse{
		OK:         true,
		Saved:      true,
		Revision:   rev,
		Validation: &validation,
		Prepare: &PreparePayload{
			Enabled:             true,
			CandidateGeneration: prep.candidate.Directory,
			GenerationID:        prep.meta.GenerationID,
			IntentDigest:        prep.meta.IntentDigest,
			RuntimeDigest:       prep.compiled.RuntimeDigest,
			Unchanged:           prep.unchanged,
			NetworkSettings:     &prep.settings,
			ConfigDocument:      string(document),
		},
	}
}

func checkTunnelAddresses(addrs []net.Addr, planned []string) error {
	for _, raw := range planned {
		prefix, err := netip.ParsePrefix(raw)
		if err != nil {
			return err
		}
		for _, addr := range addrs {
			n, ok := addr.(*net.IPNet)
			if !ok {
				continue
			}
			ip, ok := netip.AddrFromSlice(n.IP)
			if ok && ip.Unmap() == prefix.Addr().Unmap() {
				return fmt.Errorf("隧道地址 %s 已被占用，请检查其他网络客户端。Steer 未接管网络。", ip.Unmap())
			}
		}
	}
	return nil
}

// Cold start only, before setTunnelNetworkSettings installs any routes or DNS.
// A live reload already owns these sockets and follows the transaction path.
func checkColdStart(paths EnvironmentPaths, candidateDir string, addrs []net.Addr) error {
	var value model.Intent
	if candidateDir != "" {
		data, err := os.ReadFile(filepath.Join(candidateDir, "intent.json"))
		if err != nil {
			return err
		}
		value, err = model.DecodeJSON(bytes.NewReader(data))
		if err != nil {
			return err
		}
	} else {
		_, current, err := generationPaths(paths.RunDirectory, paths.StateDirectory).LoadCurrentIntent()
		if err != nil {
			current, _, err = macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
			if err != nil {
				return err
			}
		}
		value = current
	}
	if err := checkTunnelAddresses(addrs, macosplatform.NewPlan(value).Resources.TunAddresses); err != nil {
		return err
	}
	return checkLoopbackListeners(value.LocalProxies)
}

func checkLoopbackListeners(proxies []model.LocalProxy) error {
	for _, p := range proxies {
		if !p.Enabled || !net.ParseIP(p.Listen).IsLoopback() {
			continue
		}
		address := net.JoinHostPort(p.Listen, strconv.Itoa(p.ListenPort))
		l, err := net.Listen("tcp", address)
		if err != nil {
			return fmt.Errorf("本机代理端口 %s 不可用，请先检查其他客户端或更换端口。Steer 未接管网络。%w", address, err)
		}
		_ = l.Close()
	}
	return nil
}

func handleNetworkSettings(paths EnvironmentPaths, candidateDir string) OperationResponse {
	if candidateDir != "" {
		if raw, err := os.ReadFile(filepath.Join(candidateDir, "network-settings.json")); err == nil {
			return OperationResponse{OK: true, Payload: raw}
		}
	}
	rPaths := generationPaths(paths.RunDirectory, paths.StateDirectory)
	if current, err := rPaths.LoadCurrent(); err == nil {
		genDir := filepath.Join(rPaths.GenerationsDirectory, current.Directory)
		if rawPlan, readErr := os.ReadFile(filepath.Join(genDir, "platform.json")); readErr == nil {
			var plan macosplatform.Plan
			if json.Unmarshal(rawPlan, &plan) == nil && len(plan.Resources.TunAddresses) > 0 {
				if settings, sErr := plan.NetworkSettings(); sErr == nil {
					return okPayload(settings)
				}
			}
		}
		settingsPath := filepath.Join(genDir, "network-settings.json")
		if raw, readErr := os.ReadFile(settingsPath); readErr == nil {
			return OperationResponse{OK: true, Payload: raw}
		}
	}
	value, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
	if err != nil {
		return errResp(err.Error())
	}
	settings, err := macosplatform.NewPlan(value).NetworkSettings()
	if err != nil {
		return errResp(err.Error())
	}
	return okPayload(settings)
}

// The host only promotes its local candidate after a confirmed provider activation.
func handleRecordApply(paths EnvironmentPaths, req OperationRequest) OperationResponse {
	value, _, loadErr := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
	if loadErr != nil {
		return errResp(loadErr.Error())
	}
	compiled := compiler.Compile(value, macosplatform.NewPlan(value).NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory))

	result := coreapply.Result{
		OK:                  req.Applied && req.TunnelError == "",
		Error:               req.TunnelError,
		CandidateGeneration: req.CandidateDir,
		Activated:           req.Applied && value.Main.Enabled,
		Restarted:           req.Restarted,
		IntentDigest:        compiled.IntentDigest,
		RuntimeDigest:       compiled.RuntimeDigest,
	}

	if result.OK && req.CandidateDir != "" {
		if filepath.Dir(req.CandidateDir) != filepath.Join(paths.RunDirectory, "generations") {
			return errResp("invalid local candidate directory")
		}
		meta, err := readGenerationMetadata(req.CandidateDir)
		if err != nil || meta.IntentDigest != req.ExpectedRevision {
			return errResp("本地候选配置已变更")
		}
		if err := publishNECandidate(paths.RunDirectory, generation.Candidate{Directory: req.CandidateDir}, meta); err != nil {
			return errResp(err.Error())
		}
		_ = pruneNEGenerations(paths.RunDirectory, req.CandidateDir)
		result.Generation = req.CandidateDir
		result.IntentDigest = meta.IntentDigest
		result.RuntimeDigest = readNERuntimeStatus(paths, true, "", nil).RuntimeDigest
	} else if !value.Main.Enabled && req.Applied {
		_ = cleanupDisabledRuntime(paths.RunDirectory)
		result.Activated = false
		result.Restarted = false
	} else if !req.Applied && req.CandidateDir != "" {
		removeUnpublishedCandidate(paths, req.CandidateDir)
	}

	if err := writeLastApplyRecord(paths.RunDirectory, result); err != nil {
		return errResp(err.Error())
	}
	status := readNERuntimeStatus(paths, req.TunnelConnected, req.TunnelError, nil)
	return OperationResponse{
		OK:          result.OK,
		Applied:     result.OK,
		ApplyResult: &result,
		Status:      &status,
		Error:       result.Error,
	}
}

func handleDiff(paths EnvironmentPaths, rawDoc string) OperationResponse {
	var cand model.Intent
	var err error
	if strings.TrimSpace(rawDoc) != "" {
		cand, err = model.DecodeJSON(strings.NewReader(rawDoc))
	} else {
		cand, _, err = macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Load()
	}
	if err != nil {
		return errResp(err.Error())
	}
	cand, _ = subscription.PruneOrphanPolicyObjects(cand)
	if completed, compErr := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Complete(cand); compErr == nil {
		cand = completed
	}
	active := macosplatform.ReadActiveIntent(paths.BackendOptions())
	opts := macosplatform.NewPlan(cand).NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory)
	return okPayload(uistate.BuildDiff(active, cand, opts))
}

func handleProbe(ctx context.Context, paths EnvironmentPaths, req OperationRequest) OperationResponse {
	if req.NodeID != "" && req.RouteID != "" {
		return errResp("probe node and route are mutually exclusive")
	}
	if req.Kind != "direct" && req.Kind != "proxy" && req.Kind != "speedtest" {
		return errResp(fmt.Sprintf("unsupported probe kind %q", req.Kind))
	}
	if (req.NodeID != "" || req.RouteID != "") && req.Kind != "speedtest" {
		return errResp("node and route probes require kind speedtest")
	}

	scope := "overview"
	objectID := ""
	reportKind := req.Kind
	if req.NodeID != "" {
		scope, objectID = "nodes", req.NodeID
	} else if req.RouteID != "" {
		scope, objectID = "routes", req.RouteID
	}
	if scope != "overview" {
		if req.Download {
			reportKind = "download"
		} else {
			reportKind = "connect"
		}
	}

	probeCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()

	var report probe.Report
	var probeErr error
	if scope == "overview" {
		report, probeErr = macosplatform.ProbeOverviewWithGeoData(probeCtx, paths.ConfigPath, paths.StateDirectory, paths.RunDirectory, paths.GeoDataDirectory, req.Kind, nil)
	} else {
		report, probeErr = runNodeOrRouteProbeInProcess(probeCtx, paths, scope, objectID, reportKind, req.Download)
	}

	saveLock, lockErr := acquireOperationLock(paths.RunDirectory)
	if lockErr != nil {
		return errResp(lockErr.Error())
	}
	opts := paths.BackendOptions()
	var saveErr error
	if probeErr != nil {
		saveErr = macosplatform.SaveTestFailure(paths.ConfigPath, opts, scope, objectID, reportKind, probeErr)
	} else {
		saveErr = macosplatform.SaveTestReport(opts, report)
	}
	_ = saveLock.Close()
	if saveErr != nil {
		return errResp(saveErr.Error())
	}

	results := macosplatform.ReadLatestProbeResults(paths.ConfigPath, opts)
	latest, ok := probe.FindLatestProbeResult(results, scope, objectID, reportKind)
	if !ok {
		if probeErr != nil {
			return errResp(probeErr.Error())
		}
		return errResp("latest probe result was not persisted")
	}
	return okPayload(latest)
}

func runNodeOrRouteProbeInProcess(
	ctx context.Context,
	paths EnvironmentPaths,
	scope, objectID, reportKind string,
	download bool,
) (probe.Report, error) {
	value, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
	if err != nil {
		return probe.Report{}, err
	}
	val := macosplatform.ValidateWithGeoDataDirectory(value, paths.GeoDataDirectory)
	if !val.OK {
		return probe.Report{}, macosplatform.ValidationError{Validation: val}
	}
	target := value.Main.ProbeProxyURL
	if download {
		target = value.Main.SpeedtestProxyURL
	}

	var outbounds []any
	var finalTag string
	if scope == "nodes" {
		var foundNode *model.Node
		for i := range value.Nodes {
			if value.Nodes[i].ID == objectID {
				foundNode = &value.Nodes[i]
				break
			}
		}
		if foundNode == nil || !foundNode.Enabled {
			return probe.Report{}, fmt.Errorf("enabled node %q was not found", objectID)
		}
		outbounds = []any{compiler.CompileNodeOutbound(*foundNode)}
		finalTag = compiler.NodeOutboundTag(foundNode.ID)
	} else {
		var foundRoute *model.Route
		for i := range value.Routes {
			if value.Routes[i].ID == objectID {
				foundRoute = &value.Routes[i]
				break
			}
		}
		if foundRoute == nil || !foundRoute.Enabled || foundRoute.Kind != "single" {
			return probe.Report{}, fmt.Errorf("enabled single-node route %q was not found", objectID)
		}
		outbounds = compiler.CompileRouteChainOutbounds(value, foundRoute.ID)
		finalTag = compiler.RouteOutboundTag(foundRoute.ID)
	}

	report, err := RunInProcessProbe(ctx, value.Bootstrap, outbounds, finalTag, scope, objectID, reportKind, target, download)
	if err != nil {
		return probe.Report{}, err
	}
	report.SavedDigest = compiler.IntentDigest(value)
	return probe.SanitizeReport(report), nil
}

func handleSubscription(ctx context.Context, paths EnvironmentPaths, req OperationRequest) OperationResponse {
	fail := func(err error) OperationResponse {
		payload := subscription.ErrorPayloadOf(err)
		return OperationResponse{
			ErrorCode:  payload.ErrorCode,
			Error:      payload.Error,
			Validation: payload.Validation,
		}
	}

	switch req.Operation {
	case "subscription-status":
		statuses, err := macosplatform.ReadSubscriptionStatus(paths.ConfigPath, paths.StateDirectory)
		if err != nil {
			return fail(err)
		}
		return okPayload(struct {
			OK            bool                               `json:"ok"`
			Subscriptions []macosplatform.SubscriptionStatus `json:"subscriptions"`
		}{OK: true, Subscriptions: statuses})
	case "subscription-nodes":
		list, err := macosplatform.ListSubscriptionNodes(paths.ConfigPath, paths.StateDirectory, req.ID)
		if err != nil {
			return fail(err)
		}
		return okPayload(list)
	case "subscription-node-set":
		if req.ID == "" || req.NodeID == "" || req.Enabled == nil {
			return errResp("subscription-node-set requires id, node_id, and enabled")
		}
		if err := macosplatform.SetSubscriptionNodeEnabledWithGeoData(paths.ConfigPath, paths.StateDirectory, paths.GeoDataDirectory, req.ID, req.NodeID, *req.Enabled); err != nil {
			return fail(err)
		}
		list, err := macosplatform.ListSubscriptionNodes(paths.ConfigPath, paths.StateDirectory, "")
		if err != nil {
			return fail(err)
		}
		return okPayload(list)
	case "subscription-clean":
		if req.ID == "" || req.NodeID == "" {
			return errResp("subscription-clean requires id and node_id")
		}
		if err := macosplatform.CleanSubscriptionNodeWithGeoData(paths.ConfigPath, paths.StateDirectory, paths.GeoDataDirectory, req.ID, req.NodeID); err != nil {
			return fail(err)
		}
	case "subscription-update", "subscription-fetch", "subscription-file":
		var local *subscription.LocalSource
		if req.Operation == "subscription-file" {
			if req.ID == "" || req.Target == "" {
				return errResp("file source requires id and target")
			}
			local = &subscription.LocalSource{URL: req.Target, Document: req.Document}
		}
		if req.ID == "" && !anySubscriptionUpdateDue(paths) {
			return OperationResponse{OK: true}
		}
		// Never activate unrelated pending changes or start a disconnected VPN.
		before := neUILifecycleState{}
		if req.TunnelConnected && req.Operation != "subscription-fetch" {
			before = readNEUIState(paths, true, "")
		}
		updateCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
		defer cancel()
		updated, updateErr := macosplatform.UpdateSources(
			updateCtx, nil, paths.ConfigPath, paths.StateDirectory, paths.GeoDataDirectory, req.ID,
			DefaultTunnelManager.downloadClient(updateCtx, paths, req.TunnelConnected), local,
		)
		if updateErr != nil && (req.ID != "" || len(updated) == 0) {
			return fail(updateErr)
		}
		if len(updated) > 0 && (before.Saved.Enabled || req.TunnelConnected) && before.Saved.Validation.OK && !before.PendingApply {
			return prepareSubscriptionReload(paths, before.Saved.RuntimeDigest, req.TunnelConnected)
		}
	}

	statuses, err := macosplatform.ReadSubscriptionStatus(paths.ConfigPath, paths.StateDirectory)
	if err != nil {
		return fail(err)
	}
	return okPayload(struct {
		Subscriptions []macosplatform.SubscriptionStatus `json:"subscriptions"`
	}{Subscriptions: statuses})
}

// The packet provider's own sockets bypass the system VPN. Feed scheduled
// downloads into the live router before DNS resolution so private names and
// WireGuard routes work even when no local proxy is enabled. The HTTP client
// still checks the original hostname and certificate. No extra listener.
func (m *TunnelManager) subscriptionTransport(ctx context.Context, paths EnvironmentPaths) *http.Transport {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.engine == nil || m.engine.box == nil || m.paths.RunDirectory != paths.RunDirectory {
		return nil
	}
	router := m.engine.box.Router()
	return &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dialCtx context.Context, network, address string) (net.Conn, error) {
			if err := dialCtx.Err(); err != nil {
				return nil, err
			}
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			dest := M.ParseSocksaddr(address)
			if !dest.IsValid() || dest.Port == 0 {
				return nil, fmt.Errorf("invalid subscription destination")
			}
			client, inbound := net.Pipe()
			stop := context.AfterFunc(ctx, func() { _ = inbound.Close() })
			go router.RouteConnectionEx(ctx, inbound, adapter.InboundContext{
				Inbound: "steer-tun", InboundType: "tun",
				Source: M.ParseSocksaddr("127.0.0.1:0"), Destination: dest,
			}, func(error) { stop(); _ = inbound.Close() })
			return client, nil
		},
	}
}

// Both manual and scheduled refreshes use the provider's transactional reload.
// Updating subscription metadata or unused nodes should not reset connections.
func prepareSubscriptionReload(paths EnvironmentPaths, previousDigest string, tunnelConnected bool) OperationResponse {
	store := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory)
	value, _, err := store.LoadSaved()
	if err != nil {
		return errResp(err.Error())
	}
	wasDisabled := !value.Main.Enabled
	if wasDisabled {
		if !tunnelConnected {
			return OperationResponse{OK: true}
		}
		value.Main.Enabled = true
	}
	compiled := compiler.Compile(value, macosplatform.NewPlan(value).NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory))
	if compiled.RuntimeDigest == previousDigest {
		return OperationResponse{OK: true}
	}
	if wasDisabled {
		// Promote enabled=true in raw config.json (without attached subscription nodes)
		// only when a reload is actually needed, so TunnelClient.stage, prepare-provider,
		// and commitReload all agree during an On-Demand session reload.
		rawCfg, _, loadErr := store.Load()
		if loadErr != nil {
			return errResp("读取配置文件失败：" + loadErr.Error())
		}
		rawCfg.Main.Enabled = true
		var encoded bytes.Buffer
		if err := model.EncodeJSON(&encoded, rawCfg); err != nil {
			return errResp(err.Error())
		}
		if err := atomicWriteFile(paths.ConfigPath, normalizeDocument(encoded.Bytes()), 0o600); err != nil {
			return errResp("更新配置启用状态失败：" + err.Error())
		}
	}
	prep, err := prepareNECandidate(paths, value)
	if err != nil {
		_ = writeLastApplyRecord(paths.RunDirectory, coreapply.Result{OK: false, Error: err.Error(), RuntimeDigest: compiled.RuntimeDigest, IntentDigest: compiled.IntentDigest})
		return errResp("已保存订阅，运行配置校验失败，请检查待应用的变更")
	}
	return OperationResponse{OK: true, Prepare: &PreparePayload{
		Enabled: true, CandidateGeneration: prep.candidate.Directory,
		Unchanged: prep.unchanged, IntentDigest: prep.meta.IntentDigest,
		RuntimeDigest: prep.compiled.RuntimeDigest, NetworkSettings: &prep.settings,
	}}
}

type preparedCandidate struct {
	candidate generation.Candidate
	meta      macosplatform.GenerationMetadata
	compiled  compiler.Output
	settings  macosplatform.NENetworkSettings
	unchanged bool
}

// Local rule-set paths stay constant across database upgrades. Include
// only files actually used by this generation in the no-restart check.
func localRuleDigests(doc map[string]any) (map[string]string, error) {
	route, _ := doc["route"].(map[string]any)
	sets, _ := route["rule_set"].([]any)
	sums := map[string]string{}
	for _, item := range sets {
		set, _ := item.(map[string]any)
		path, _ := set["path"].(string)
		if set["type"] != "local" || sums[path] != "" {
			continue
		}
		f, err := os.Open(path)
		if err != nil {
			return nil, err
		}
		h := sha256.New()
		_, err = io.Copy(h, f)
		f.Close()
		if err != nil {
			return nil, err
		}
		sums[path] = fmt.Sprintf("%x", h.Sum(nil))
	}
	return sums, nil
}

func prepareNECandidate(paths EnvironmentPaths, value model.Intent) (out preparedCandidate, returnErr error) {
	plan := macosplatform.NewPlan(value)
	compiled := compiler.Compile(value, plan.NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory))
	if err := geodata.ValidateRequiredRules(compiled.GeoRuleSets); err != nil {
		return preparedCandidate{}, err
	}
	settings, err := plan.NetworkSettings()
	if err != nil {
		return preparedCandidate{}, err
	}
	rPaths := generationPaths(paths.RunDirectory, paths.StateDirectory)
	if err := os.MkdirAll(rPaths.GenerationsDirectory, 0o700); err != nil {
		return preparedCandidate{}, err
	}
	candidate, err := generation.Create(rPaths.GenerationsDirectory, value, compiled.SingBox)
	if err != nil {
		return preparedCandidate{}, err
	}
	candidateDir := candidate.Directory
	defer func() {
		if returnErr != nil && candidateDir != "" {
			_ = os.RemoveAll(candidateDir)
		}
	}()

	if err := generation.WriteJSON(filepath.Join(candidateDir, "platform.json"), plan); err != nil {
		return preparedCandidate{}, err
	}
	sums, err := localRuleDigests(compiled.SingBox)
	if err != nil {
		return preparedCandidate{}, fmt.Errorf("read local rules: %w", err)
	}
	if err := generation.WriteJSON(filepath.Join(candidateDir, "local-rules.json"), sums); err != nil {
		return preparedCandidate{}, err
	}
	if err := generation.WriteJSON(filepath.Join(candidateDir, "network-settings.json"), settings); err != nil {
		return preparedCandidate{}, err
	}
	meta := macosplatform.GenerationMetadata{
		SchemaVersion: macosplatform.RuntimeSchemaVersion,
		GenerationID:  compiled.IntentDigest,
		IntentDigest:  compiled.IntentDigest,
	}
	if err := generation.WriteJSON(filepath.Join(candidateDir, "generation.json"), meta); err != nil {
		return preparedCandidate{}, err
	}

	rawSingBox, err := os.ReadFile(filepath.Join(candidateDir, "sing-box.json"))
	if err != nil {
		return preparedCandidate{}, err
	}
	checkBytes := rawSingBox
	if directID := findEnabledDirectRouteID(value); directID != "" {
		var checkDoc map[string]any
		if json.Unmarshal(rawSingBox, &checkDoc) == nil {
			macosplatform.InjectNECaptiveAndLocalRules(checkDoc, compiler.RouteOutboundTag(directID))
			if aug, mErr := json.Marshal(checkDoc); mErr == nil {
				checkBytes = aug
			}
		}
	}
	if err := CheckSingBoxConfig(checkBytes, paths.StateDirectory); err != nil {
		return preparedCandidate{}, fmt.Errorf("sing-box native check failed: %w", err)
	}

	unchanged := false
	if current, curErr := rPaths.LoadCurrent(); curErr == nil {
		curDir := filepath.Join(rPaths.GenerationsDirectory, current.Directory)
		unchanged = generation.Unchanged(context.Background(), curDir, candidate, neRuntimeFiles, func(context.Context) error {
			return nil
		})
	}
	return preparedCandidate{
		candidate: candidate,
		meta:      meta,
		compiled:  compiled,
		settings:  settings,
		unchanged: unchanged,
	}, nil
}

func readGenerationMetadata(candidateDir string) (macosplatform.GenerationMetadata, error) {
	raw, err := os.ReadFile(filepath.Join(candidateDir, "generation.json"))
	if err != nil {
		return macosplatform.GenerationMetadata{}, fmt.Errorf("read generation.json: %w", err)
	}
	var meta macosplatform.GenerationMetadata
	if err := json.Unmarshal(raw, &meta); err != nil {
		return macosplatform.GenerationMetadata{}, fmt.Errorf("decode generation.json: %w", err)
	}
	return meta, nil
}

func publishNECandidate(runDirectory string, candidate generation.Candidate, meta macosplatform.GenerationMetadata) error {
	rPaths := generationPaths(runDirectory, "")
	return rPaths.Publish(macosplatform.PreparedGeneration{
		Candidate: candidate,
		Metadata:  meta,
	})
}

func pruneNEGenerations(runDirectory, keepDirectory string) error {
	genRoot := filepath.Join(runDirectory, "generations")
	entries, err := os.ReadDir(genRoot)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	keep := filepath.Base(keepDirectory)
	for _, entry := range entries {
		if entry.Name() == keep {
			continue
		}
		_ = os.RemoveAll(filepath.Join(genRoot, entry.Name()))
	}
	return nil
}

func cleanupDisabledRuntime(runDirectory string) error {
	if err := os.Remove(filepath.Join(runDirectory, "current.json")); err != nil && !os.IsNotExist(err) {
		return err
	}
	return os.RemoveAll(filepath.Join(runDirectory, "generations"))
}

func writeLastApplyRecord(runDirectory string, result coreapply.Result) error {
	path := filepath.Join(runDirectory, "last-apply.json")
	seq := 1
	if raw, err := os.ReadFile(path); err == nil {
		var prev coreapply.Record
		if json.Unmarshal(raw, &prev) == nil {
			if n, parseErr := strconv.Atoi(prev.Sequence); parseErr == nil && n >= 1 {
				seq = n + 1
			}
		}
	}
	rec := coreapply.Record{
		Sequence:  strconv.Itoa(seq),
		Timestamp: time.Now().UTC().Format(time.RFC3339),
		Result:    result,
	}
	encoded, err := json.MarshalIndent(rec, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile(path, append(encoded, '\n'), 0o644)
}

func readNERuntimeStatus(
	paths EnvironmentPaths,
	tunnelConnected bool,
	tunnelError string,
	liveWG []macosplatform.WireGuardPeerStatus,
) macosplatform.Status {
	status := macosplatform.DefaultStatus()
	if f, err := os.Open(filepath.Join(paths.RunDirectory, "last-apply.json")); err == nil {
		var rec coreapply.Record
		if json.NewDecoder(f).Decode(&rec) == nil {
			status.LastApply = &rec
		}
		_ = f.Close()
	}
	rPaths := generationPaths(paths.RunDirectory, paths.StateDirectory)
	current, value, err := rPaths.LoadCurrentIntent()
	if err == nil {
		status.GenerationID = current.GenerationID
		status.IntentDigest = current.IntentDigest
		genSingBox := filepath.Join(rPaths.GenerationsDirectory, current.Directory, "sing-box.json")
		if raw, readErr := os.ReadFile(genSingBox); readErr == nil {
			var doc map[string]any
			if json.Unmarshal(raw, &doc) == nil {
				status.RuntimeDigest = compiler.RuntimeDigest(value, doc)
			}
		}
		if len(liveWG) > 0 {
			status.WireGuard = append([]macosplatform.WireGuardPeerStatus(nil), liveWG...)
		}
		if tunnelConnected && tunnelError == "" {
			status.Healthy = true
		} else if tunnelError != "" {
			status.Error = tunnelError
		}
	} else {
		if _, ptrErr := os.Stat(filepath.Join(paths.RunDirectory, "current.json")); !os.IsNotExist(ptrErr) {
			status.Error = err.Error()
		} else if tunnelError != "" {
			status.Error = tunnelError
		} else if tunnelConnected {
			status.Error = "隧道已连接，但无法读取运行配置"
		}
	}
	return status
}

func readNEUIState(paths EnvironmentPaths, tunnelConnected bool, tunnelError string) neUILifecycleState {
	value, _, loadErr := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).LoadSaved()
	validation := model.Validation{
		OK:            false,
		Errors:        []model.Issue{},
		Warnings:      []model.Issue{},
		WarningGroups: []model.WarningGroup{},
	}
	saved := uistate.IntentState{Counts: uistate.Counts{}, Validation: validation}
	var valErr macosplatform.ValidationError
	if errors.As(loadErr, &valErr) {
		saved.Validation = valErr.Validation
	} else if loadErr == nil {
		originalEnabled := value.Main.Enabled
		effective := value
		if tunnelConnected && !effective.Main.Enabled {
			// When On-Demand cold-booted a tunnel while saved config still has enabled=false,
			// compute RuntimeDigest with Enabled=true so pendingApply matches the running tunnel.
			effective.Main.Enabled = true
		}
		validation = macosplatform.ValidateWithGeoDataDirectory(effective, paths.GeoDataDirectory)
		saved = uistate.FromIntent(
			effective,
			validation,
			macosplatform.NewPlan(effective).NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory),
		)
		saved.Enabled = originalEnabled
	} else {
		saved.Validation.Errors = append(saved.Validation.Errors, model.Issue{
			Code:       "CONFIG_READ_FAILED",
			ObjectType: "steer",
			Message:    "The saved configuration could not be read.",
		})
	}
	active := readNERuntimeStatus(paths, tunnelConnected, tunnelError, nil)
	pendingSaved := saved
	if tunnelConnected {
		pendingSaved.Enabled = true
	}
	pendingApply := uistate.PendingApply(pendingSaved, active.GenerationID, active.RuntimeDigest, active.LastApply)
	// On macOS Network Extension, the connection toggle owns whether the VPN
	// session is live. When disconnected, there is no running runtime to drift
	// from, so saved main.enabled=true (e.g. after system disconnect, sleep,
	// upgrade, or a failed start) or a leftover current.json must not surface
	// a phantom "saved configuration not applied" banner.
	if !tunnelConnected {
		pendingApply = false
	}
	return neUILifecycleState{Saved: saved, Active: active, PendingApply: pendingApply}
}

func ensureDefaultConfigAndMigrate(paths EnvironmentPaths) error {
	for _, dir := range []string{
		filepath.Dir(paths.ConfigPath),
		paths.StateDirectory,
		paths.RunDirectory,
	} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return fmt.Errorf("prepare directory %s: %w", dir, err)
		}
	}
	if _, err := os.Stat(paths.ConfigPath); os.IsNotExist(err) {
		imported, importErr := importLegacyInstallationIfAvailable(paths)
		if importErr != nil {
			return importErr
		}
		if !imported {
			if writeErr := atomicWriteFile(paths.ConfigPath, []byte(DefaultConfigSeedJSON), 0o600); writeErr != nil {
				return fmt.Errorf("seed default macOS configuration: %w", writeErr)
			}
		}
	}
	if macosplatform.NeedsMigration(paths.ConfigPath) {
		if _, err := macosplatform.Migrate(paths.ConfigPath, paths.StateDirectory); err != nil {
			return fmt.Errorf("migrate configuration to schema %d: %w", model.SchemaVersion, err)
		}
	}
	return nil
}

func importLegacyInstallationIfAvailable(paths EnvironmentPaths) (bool, error) {
	legacyRoot := strings.TrimSpace(paths.LegacySupportDirectory)
	if legacyRoot == "" {
		return false, nil
	}
	rawConfig, err := os.ReadFile(filepath.Join(legacyRoot, "config", "config.json"))
	if err != nil {
		return false, nil
	}
	copyDirectoryBestEffort(filepath.Join(legacyRoot, "state"), paths.StateDirectory)

	// Force main.enabled=false when legacy LaunchDaemon plists still exist so
	// NE will not collide with an active LaunchDaemon tunnel before cleanup.
	if hasLegacyLaunchDaemons(legacyRoot) {
		var generic map[string]any
		if json.Unmarshal(rawConfig, &generic) == nil {
			if mainObj, ok := generic["main"].(map[string]any); ok {
				mainObj["enabled"] = false
				if updated, mErr := json.MarshalIndent(generic, "", "  "); mErr == nil {
					rawConfig = append(updated, '\n')
				}
			}
		}
	}
	if err := atomicWriteFile(paths.ConfigPath, normalizeDocument(rawConfig), 0o600); err != nil {
		return false, fmt.Errorf("import legacy macOS configuration: %w", err)
	}
	return true, nil
}

func hasLegacyLaunchDaemons(legacyRoot string) bool {
	trimmed := strings.TrimSpace(legacyRoot)
	if trimmed == "" {
		return false
	}
	if _, err := os.Stat(filepath.Join(trimmed, "launchd-installed")); err == nil {
		return true
	}
	if trimmed != "/Library/Application Support/Steer" {
		return false
	}
	for _, p := range LegacyLaunchDaemonArtifactPaths {
		if _, err := os.Stat(p); err == nil {
			return true
		}
	}
	return false
}

func copyDirectoryBestEffort(srcDir, dstDir string) {
	info, err := os.Stat(srcDir)
	if err != nil || !info.IsDir() || dstDir == "" {
		return
	}
	_ = filepath.WalkDir(srcDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		rel, relErr := filepath.Rel(srcDir, path)
		if relErr != nil || rel == "." {
			return nil
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			_ = os.MkdirAll(target, 0o700)
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if _, existsErr := os.Stat(target); existsErr == nil {
			return nil
		}
		if data, readErr := os.ReadFile(path); readErr == nil {
			_ = atomicWriteFile(target, data, 0o600)
		}
		return nil
	})
}

func removeUnpublishedCandidate(paths EnvironmentPaths, candidateDir string) {
	if strings.TrimSpace(candidateDir) == "" || paths.RunDirectory == "" {
		return
	}
	rPaths := generationPaths(paths.RunDirectory, paths.StateDirectory)
	if current, err := rPaths.LoadCurrent(); err == nil {
		activeDir := filepath.Clean(filepath.Join(rPaths.GenerationsDirectory, current.Directory))
		if filepath.Clean(candidateDir) == activeDir || filepath.Base(candidateDir) == current.Directory {
			return
		}
	}
	genRoot := filepath.Clean(rPaths.GenerationsDirectory)
	cleanCand := filepath.Clean(candidateDir)
	if strings.HasPrefix(cleanCand, genRoot+string(os.PathSeparator)) {
		_ = os.RemoveAll(cleanCand)
	}
}

func findEnabledDirectRouteID(value model.Intent) string {
	for _, r := range value.Routes {
		if r.Enabled && r.Kind == "direct" {
			return r.ID
		}
	}
	return ""
}

func generationPaths(runDirectory, stateDirectory string) macosplatform.Paths {
	root := filepath.Clean(runDirectory)
	return macosplatform.Paths{
		Root:                 root,
		GenerationsDirectory: filepath.Join(root, "generations"),
		StateDirectory:       stateDirectory,
	}
}

func atomicWriteFile(path string, content []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".steer-ne-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(content); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpName, path)
}
