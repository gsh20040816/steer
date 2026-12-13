// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	coreapply "github.com/gsh20040816/steer/go/internal/apply"
	"github.com/gsh20040816/steer/go/internal/capability"
	"github.com/gsh20040816/steer/go/internal/compiler"
	"github.com/gsh20040816/steer/go/internal/geodata"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/platform/openwrt"
	coreprobe "github.com/gsh20040816/steer/go/internal/probe"
	"github.com/gsh20040816/steer/go/internal/subscription"
	"github.com/gsh20040816/steer/go/internal/telemetry"
	"github.com/gsh20040816/steer/go/internal/uistate"
)

var version = "development"

const applyLockTimeout = 2 * time.Minute

func main() {
	if err := run(os.Args[1:]); err != nil {
		if len(os.Args) < 2 || os.Args[1] != "apply" {
			fmt.Fprintln(os.Stderr, err)
		}
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return usage()
	}
	switch args[0] {
	case "_supervise":
		return runSupervise(args[1:])
	case "version":
		fmt.Println(version)
		return nil
	case "validate":
		return runValidate(args[1:])
	case "apply":
		return runApply(args[1:])
	case "health":
		return runHealth(args[1:])
	case "status":
		return runStatus(args[1:])
	case "telemetry":
		return runTelemetry(args[1:])
	case "close-connection":
		return runCloseConnection(args[1:])
	case "select-proxy":
		return runSelectProxy(args[1:])
	case "delay-test":
		return runDelayTest(args[1:])
	case "logs":
		return runLogs(args[1:])
	case "probe":
		return runProbe(args[1:])
	case "subscription":
		return runSubscription(args[1:])
	case "geo-catalog":
		return runGeoCatalog(args[1:])
	case "cleanup":
		return runCleanup(args[1:])
	case "_parse-nodes":
		return runParseNodes(args[1:])
	case "_export-node":
		return runExportNode(args[1:])
	case "_export-intent":
		return runExportIntent(args[1:])
	case "_runtime":
		return runRuntime(args[1:])
	case "_diagnostics":
		return runDiagnostics(args[1:])
	case "_probe-results":
		return runProbeResults(args[1:])
	case "_state":
		return runUIState(args[1:])
	case "_diff":
		return runDiff(args[1:])
	case "_start":
		return runServiceStart(args[1:])
	case "_migrate":
		return runMigrate(args[1:])
	default:
		return usage()
	}
}

func runTelemetry(args []string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	writeJSON(telemetry.Collect(ctx, ""))
	return nil
}

func runCloseConnection(args []string) error {
	id := ""
	if len(args) > 0 {
		id = args[0]
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := telemetry.CloseConnection(ctx, "", id); err != nil {
		return err
	}
	writeJSON(map[string]any{"ok": true})
	return nil
}

func runSelectProxy(args []string) error {
	return runSelectProxyWithAddr(args, telemetry.DefaultClashAddr)
}

func runSelectProxyWithAddr(args []string, clashAddr string) error {
	if len(args) != 2 || strings.TrimSpace(args[0]) == "" || strings.TrimSpace(args[1]) == "" {
		err := errors.New("usage: steer select-proxy <group> <target>")
		writeJSON(map[string]any{"ok": false, "error": err.Error()})
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := telemetry.SelectProxy(ctx, clashAddr, args[0], args[1]); err != nil {
		writeJSON(map[string]any{"ok": false, "error": err.Error()})
		return err
	}
	writeJSON(map[string]any{"ok": true})
	return nil
}

func runDelayTest(args []string) error {
	return runDelayTestWithAddr(args, telemetry.DefaultClashAddr)
}

func runDelayTestWithAddr(args []string, clashAddr string) error {
	flags := flag.NewFlagSet("delay-test", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	group := flags.String("group", "", "selector/urltest group tag")
	target := flags.String("target", "", "proxy/outbound tag")
	probeURLFlag := flags.String("url", "", "override delay test URL")
	timeoutMS := flags.Int("timeout-ms", 0, "timeout in milliseconds")
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		writeJSON(map[string]any{"ok": false, "error": err.Error()})
		return err
	}
	if flags.NArg() != 0 || (strings.TrimSpace(*group) == "" && strings.TrimSpace(*target) == "") {
		err := errors.New("usage: steer delay-test --group <tag> | --target <tag>")
		writeJSON(map[string]any{"ok": false, "error": err.Error()})
		return err
	}
	probeURL := strings.TrimSpace(*probeURLFlag)
	if probeURL == "" {
		if active := openwrt.ReadActiveIntent(*runDirectory); active != nil && strings.TrimSpace(active.Main.ProbeProxyURL) != "" {
			probeURL = active.Main.ProbeProxyURL
		} else if saved, decodeVal := loadIntent(*configPath, *nodeDirectory); decodeVal.OK && strings.TrimSpace(saved.Main.ProbeProxyURL) != "" {
			probeURL = saved.Main.ProbeProxyURL
		}
	}
	timeout := time.Duration(*timeoutMS) * time.Millisecond
	wait := telemetry.DefaultDelayTimeout
	if timeout > 0 {
		wait = timeout
	}
	ctx, cancel := context.WithTimeout(context.Background(), wait+3*time.Second)
	defer cancel()

	if g := strings.TrimSpace(*group); g != "" {
		delays, err := telemetry.TestGroupDelay(ctx, clashAddr, g, probeURL, timeout)
		if err != nil {
			writeJSON(map[string]any{"ok": false, "error": err.Error()})
			return err
		}
		writeJSON(map[string]any{"ok": true, "group": g, "delays": delays})
		return nil
	}
	t := strings.TrimSpace(*target)
	delayMS, err := telemetry.TestProxyDelay(ctx, clashAddr, t, probeURL, timeout)
	if err != nil {
		writeJSON(map[string]any{"ok": false, "error": err.Error()})
		return err
	}
	writeJSON(map[string]any{"ok": true, "target": t, "delay_ms": delayMS, "delays": map[string]int{t: delayMS}})
	return nil
}

func runDiff(args []string) error {
	flags := flag.NewFlagSet("_diff", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_diff accepts flags only")
	}
	value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
	if !decodeValidation.OK {
		writeJSON(map[string]any{"ok": false, "error": "configuration decode failed", "validation": decodeValidation})
		return errors.New("configuration decode failed")
	}
	active := openwrt.ReadActiveIntent(*runDirectory)
	diff := uistate.BuildDiff(active, value, compiler.Options{
		StateDirectory: *stateDirectory, GeoDataDirectory: *seedDirectory,
		Target: openwrt.NewPlan(value).CompilerTarget(),
	})
	writeJSON(struct {
		OK bool `json:"ok"`
		uistate.IntentDiff
	}{OK: true, IntentDiff: diff})
	return nil
}

func runLogs(args []string) error {
	lines := 120
	if len(args) > 0 {
		if n, err := strconv.Atoi(args[0]); err == nil && n > 0 {
			lines = n
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	writeJSON(map[string]any{"lines": telemetry.RecentLogs(ctx, lines)})
	return nil
}

type uiLifecycleState struct {
	Saved        uistate.IntentState `json:"saved"`
	Active       openwrt.Status      `json:"active"`
	PendingApply bool                `json:"pending_apply"`
}

func runUIState(args []string) error {
	flags := flag.NewFlagSet("_state", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	nftBinary := flags.String("nft", "/usr/sbin/nft", "nft binary")
	savedOnly := flags.Bool("saved-only", false, "omit Active runtime inspection")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_state accepts flags only")
	}
	value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
	saved := uistate.IntentState{Counts: uistate.Counts{}, Validation: decodeValidation}
	if decodeValidation.OK {
		validation := openwrt.ValidateWithGeoDataDirectory(value, *seedDirectory)
		saved = uistate.FromIntent(value, validation, compiler.Options{
			StateDirectory: *stateDirectory, GeoDataDirectory: *seedDirectory,
			Target: openwrt.NewPlan(value).CompilerTarget(),
		})
	}
	active := openwrt.Status{}
	if !*savedOnly {
		active = openwrt.ReadStatus(context.Background(), openwrt.ExecRunner{}, *runDirectory, *nftBinary)
	}
	pendingApply := uistate.PendingApply(saved, active.Generation, active.RuntimeDigest, active.LastApply)
	writeJSON(uiLifecycleState{Saved: saved, Active: active, PendingApply: pendingApply})
	return nil
}

func runDiagnostics(args []string) error {
	flags := flag.NewFlagSet("_diagnostics", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_diagnostics accepts flags only")
	}
	writeJSON(openwrt.ReadDiagnostics(*configPath, *nodeDirectory, *runDirectory, *stateDirectory))
	return nil
}

func runProbeResults(args []string) error {
	flags := flag.NewFlagSet("_probe-results", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_probe-results accepts flags only")
	}
	writeJSON(openwrt.ReadLatestProbeResults(*configPath, *nodeDirectory, *runDirectory, *stateDirectory))
	return nil
}

func runExportIntent(args []string) error {
	flags := flag.NewFlagSet("_export-intent", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_export-intent accepts flags only")
	}
	value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
	if !decodeValidation.OK {
		writeJSON(decodeValidation)
		return errors.New("configuration decode failed")
	}
	writeJSON(value)
	return nil
}

func runExportNode(args []string) error {
	flags := flag.NewFlagSet("_export-node", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	nodeID := flags.String("id", "", "node ID")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *nodeID == "" {
		return errors.New("_export-node requires --id")
	}
	value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
	if !decodeValidation.OK {
		writeJSON(map[string]any{"ok": false, "error_code": "NODE_EXPORT_FAILED", "error": "Unable to decode the node configuration."})
		return nil
	}
	for _, node := range value.Nodes {
		if node.ID != *nodeID {
			continue
		}
		uri, err := subscription.EncodeURI(node)
		if err != nil {
			writeJSON(map[string]any{"ok": false, "error_code": "NODE_EXPORT_UNSUPPORTED", "error": err.Error()})
			return nil
		}
		writeJSON(map[string]any{"ok": true, "uri": uri})
		return nil
	}
	writeJSON(map[string]any{"ok": false, "error_code": "NODE_NOT_FOUND", "error": "The requested Node does not exist."})
	return nil
}

func runRuntime(args []string) error {
	flags := flag.NewFlagSet("_runtime", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	seedDirectory := flags.String("geodata", "/usr/share/steer/geodata-seed", "package Geo seed")
	singBoxBinary := flags.String("sing-box", "/usr/bin/sing-box", "sing-box executable")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_runtime accepts flags only")
	}
	result := map[string]any{"steer": version, "canonical_schema": model.SchemaVersion}
	if output, err := exec.Command(*singBoxBinary, "version").CombinedOutput(); err == nil {
		report := capability.Parse(string(output), nil)
		result["sing_box"] = map[string]any{"version": report.Version, "tags": report.Tags}
	} else {
		result["sing_box"] = map[string]any{"error": strings.TrimSpace(string(output))}
	}
	if manifest, err := geodata.ReadManifest(*seedDirectory); err == nil {
		result["geodata"] = map[string]any{"version": manifest.Upstream.Version, "rule_count": len(manifest.Rules)}
	} else {
		result["geodata_error"] = err.Error()
	}
	writeJSON(result)
	return nil
}

func runParseNodes(args []string) error {
	flags := flag.NewFlagSet("_parse-nodes", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	outputPath := flags.String("output", "", "private JSON result path")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 || *outputPath == "" || !filepath.IsAbs(*outputPath) {
		return errors.New("_parse-nodes requires an absolute --output path")
	}
	content, err := io.ReadAll(io.LimitReader(os.Stdin, (16<<20)+1))
	if err != nil {
		return fmt.Errorf("read node import: %w", err)
	}
	if len(content) > 16<<20 {
		return errors.New("node import exceeds 16 MiB")
	}
	parsed := subscription.ParseList(string(content))
	if len(parsed.Nodes) == 0 {
		return fmt.Errorf("node import contained no valid nodes (%d skipped)", parsed.Skipped)
	}
	encoded, err := json.Marshal(struct {
		Nodes          []model.Node                 `json:"nodes"`
		Skipped        int                          `json:"skipped"`
		SkippedReasons []subscription.SkippedReason `json:"skipped_reasons,omitempty"`
	}{Nodes: parsed.Nodes, Skipped: parsed.Skipped, SkippedReasons: parsed.SkippedReasons})
	if err != nil {
		return err
	}
	file, err := os.OpenFile(*outputPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return fmt.Errorf("create private node import result: %w", err)
	}
	defer file.Close()
	if _, err := file.Write(append(encoded, '\n')); err != nil {
		return fmt.Errorf("write private node import result: %w", err)
	}
	return nil
}

func runValidate(args []string) error {
	flags := flag.NewFlagSet("validate", flag.ContinueOnError)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("validate accepts flags only")
	}
	value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
	if !decodeValidation.OK {
		writeJSON(decodeValidation)
		return errors.New("configuration decode failed")
	}
	validation := openwrt.ValidateWithGeoDataDirectory(value, *seedDirectory)
	writeJSON(validation)
	if !validation.OK {
		return errors.New("configuration validation failed")
	}
	return nil
}

func runApply(args []string) error {
	flags := flag.NewFlagSet("apply", flag.ContinueOnError)
	enabledText := flags.String("enabled", "", "change only the saved enabled state before applying")
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	singBoxPath := flags.String("sing-box", "/usr/bin/sing-box", "sing-box binary")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	nftBinary := flags.String("nft", "/usr/sbin/nft", "nft binary")
	initScript := flags.String("init", "/etc/init.d/steer", "procd init script")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("apply accepts flags only")
	}
	if *enabledText != "" && *enabledText != "true" && *enabledText != "false" {
		return errors.New("enabled must be true or false")
	}
	saved := false
	return runLockedApplyOutput(*runDirectory, func() (coreapply.Result, error) {
		value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
		if !decodeValidation.OK {
			return coreapply.Result{Validation: &decodeValidation}, errors.New("configuration decode failed")
		}
		if *enabledText != "" {
			value.Main.Enabled = *enabledText == "true"
		}
		validation := openwrt.ValidateWithGeoDataDirectory(value, *seedDirectory)
		if !validation.OK {
			return coreapply.Result{Validation: &validation}, openwrt.ValidationError{Validation: validation}
		}
		if *enabledText != "" {
			if err := openwrt.SetSavedEnabled(context.Background(), *configPath, value.Main.Enabled); err != nil {
				return coreapply.Result{}, err
			}
			saved = true
		}
		if _, err := openwrt.PruneOrphanPolicyObjectsInUCI(*configPath); err != nil {
			return coreapply.Result{}, err
		}
		backend := openwrt.NewBackend(openwrt.ExecRunner{}, value, openwrt.BackendOptions{
			RunDirectory: *runDirectory, StateDirectory: *stateDirectory, SingBoxBinary: *singBoxPath,
			GeoDataDirectory: *seedDirectory, NFTBinary: *nftBinary, InitScript: *initScript,
		})
		result, err := coreapply.Run(context.Background(), value, backend.CompilerOptions(), backend)
		if err == nil {
			// LuCI deletes subscriptions straight from UCI; their stored nodes
			// are never attached and are reclaimed here. Failure is harmless.
			_ = openwrt.RemoveOrphanNodes(*configPath, *nodeDirectory)
		}
		return result, err
	}, func(result coreapply.Result) {
		if *enabledText == "" {
			writeJSON(result)
			return
		}
		writeJSON(struct {
			coreapply.Result
			Saved   bool `json:"saved"`
			Applied bool `json:"applied"`
		}{Result: result, Saved: saved, Applied: result.OK})
	})
}

func runLockedApplyOutput(runDirectory string, operation func() (coreapply.Result, error), output func(coreapply.Result)) error {
	lock, err := acquireApplyLock(runDirectory)
	if err != nil {
		return err
	}
	defer lock.Close()
	result, err := operation()
	if err != nil {
		result.OK = false
		result.Error = err.Error()
	}
	if recordErr := writeApplyRecord(runDirectory, coreapply.Record{Sequence: strconv.FormatInt(time.Now().UnixNano(), 10), Result: result}); recordErr != nil {
		combined := recordErr
		if err != nil {
			combined = errors.Join(err, recordErr)
		}
		result.OK = false
		result.Error = combined.Error()
		output(result)
		return combined
	}
	output(result)
	return err
}

func acquireApplyLock(runDirectory string) (*os.File, error) {
	ctx, cancel := context.WithTimeout(context.Background(), applyLockTimeout)
	defer cancel()
	return acquireApplyLockContext(ctx, runDirectory)
}

func acquireApplyLockContext(ctx context.Context, runDirectory string) (*os.File, error) {
	if err := os.MkdirAll(runDirectory, 0o755); err != nil {
		return nil, fmt.Errorf("create runtime directory for Apply lock: %w", err)
	}
	lock, err := os.OpenFile(filepath.Join(runDirectory, "apply.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open Apply lock: %w", err)
	}
	for {
		err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return lock, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EAGAIN) {
			lock.Close()
			return nil, fmt.Errorf("lock Apply transaction: %w", err)
		}
		timer := time.NewTimer(50 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			lock.Close()
			return nil, fmt.Errorf("lock Apply transaction: %w", ctx.Err())
		case <-timer.C:
		}
	}
}

func runServiceStart(args []string) error {
	flags := flag.NewFlagSet("_start", flag.ContinueOnError)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	singBoxPath := flags.String("sing-box", "/usr/bin/sing-box", "sing-box binary")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	nftBinary := flags.String("nft", "/usr/sbin/nft", "nft binary")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_start accepts flags only")
	}
	lock, err := acquireApplyLock(*runDirectory)
	if err != nil {
		return err
	}
	defer lock.Close()
	// The first boot after an upgrade may still find schema 9.
	if _, err := openwrt.Migrate(context.Background(), *configPath, *stateDirectory, *nodeDirectory); err != nil {
		return fmt.Errorf("migrate configuration to schema %d: %w", model.SchemaVersion, err)
	}
	value, decodeValidation := loadIntent(*configPath, *nodeDirectory)
	if !decodeValidation.OK {
		return errors.New(decodeValidation.Errors[0].Message)
	}
	validation := openwrt.ValidateWithGeoDataDirectory(value, *seedDirectory)
	if !validation.OK {
		issue := validation.Errors[0]
		return fmt.Errorf("configuration validation failed at %s %q option %q: %s", issue.ObjectType, issue.ObjectID, issue.Option, issue.Message)
	}
	if !value.Main.Enabled {
		return errors.New("cannot start a disabled configuration")
	}
	backend := openwrt.NewBackend(openwrt.ExecRunner{}, value, openwrt.BackendOptions{
		RunDirectory: *runDirectory, StateDirectory: *stateDirectory, GeoDataDirectory: *seedDirectory, SingBoxBinary: *singBoxPath, NFTBinary: *nftBinary,
	})
	compiled := compiler.Compile(value, backend.CompilerOptions())
	candidate, err := backend.Prepare(context.Background(), value, compiled)
	if err != nil {
		return err
	}
	if err := backend.ActivateForServiceStart(context.Background(), candidate); err != nil {
		return err
	}
	return backend.Finalize(context.Background(), candidate)
}

func runStatus(args []string) error {
	flags := flag.NewFlagSet("status", flag.ContinueOnError)
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	nftBinary := flags.String("nft", "/usr/sbin/nft", "nft binary")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("status accepts flags only")
	}
	writeJSON(openwrt.ReadStatus(context.Background(), openwrt.ExecRunner{}, *runDirectory, *nftBinary))
	return nil
}

func runHealth(args []string) error {
	flags := flag.NewFlagSet("health", flag.ContinueOnError)
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	nftBinary := flags.String("nft", "/usr/sbin/nft", "nft binary")
	timeout := flags.Duration("timeout", 10*time.Second, "local readiness deadline")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("health accepts flags only")
	}
	return openwrt.WaitCurrentHealthy(context.Background(), openwrt.ExecRunner{}, *runDirectory, *nftBinary, *timeout)
}

func runProbe(args []string) error {
	flags := flag.NewFlagSet("probe", flag.ContinueOnError)
	runDirectory := flags.String("run-dir", "/run/steer", "runtime state directory")
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "generated state directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	singBoxPath := flags.String("sing-box", "/usr/bin/sing-box", "sing-box binary")
	kind := flags.String("kind", "direct", "probe kind: direct, proxy or speedtest")
	nodeID := flags.String("node", "", "run a temporary test through this node")
	routeID := flags.String("route", "", "run a temporary test through this route and its detour chain")
	download := flags.Bool("download", false, "download the complete speed-test response")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("probe accepts flags only")
	}
	if *nodeID != "" && *routeID != "" {
		return errors.New("--node and --route are mutually exclusive")
	}
	if *nodeID != "" || *routeID != "" {
		if *kind != "speedtest" {
			return errors.New("--node and --route require --kind speedtest")
		}
		var err error
		if *nodeID != "" {
			_, err = openwrt.SpeedTestNode(context.Background(), *configPath, *nodeDirectory, *stateDirectory, *singBoxPath, *nodeID, *download)
		} else {
			_, err = openwrt.SpeedTestRoute(context.Background(), *configPath, *nodeDirectory, *stateDirectory, *singBoxPath, *routeID, *download)
		}
		scope, objectID := "nodes", *nodeID
		if *routeID != "" {
			scope, objectID = "routes", *routeID
		}
		testKind := "connect"
		if *download {
			testKind = "download"
		}
		results := openwrt.ReadLatestProbeResults(*configPath, *nodeDirectory, *runDirectory, *stateDirectory)
		if latest, ok := coreprobe.FindLatestProbeResult(results, scope, objectID, testKind); ok {
			writeJSON(latest)
			return nil
		}
		if err == nil {
			err = errors.New("latest probe result was not persisted")
		}
		return err
	}
	_, err := openwrt.ProbeOverview(context.Background(), *configPath, *nodeDirectory, *runDirectory, *stateDirectory, *kind, nil)
	results := openwrt.ReadLatestProbeResults(*configPath, *nodeDirectory, *runDirectory, *stateDirectory)
	if latest, ok := coreprobe.FindLatestProbeResult(results, "overview", "", *kind); ok {
		writeJSON(latest)
		return nil
	}
	if err == nil {
		err = errors.New("latest probe result was not persisted")
	}
	return err
}

func runSubscription(args []string) error {
	commands := map[string]bool{"update": true, "status": true, "clean": true, "nodes": true, "node": true}
	if len(args) == 0 || !commands[args[0]] {
		return errors.New("usage: steer subscription update|status|nodes [--id ID] | clean --id ID --node NODE_ID | node --id ID --node NODE_ID --enabled 0|1")
	}
	command := args[0]
	flags := flag.NewFlagSet("subscription", flag.ContinueOnError)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "subscription snapshot directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	runDirectory := flags.String("run-dir", "/run/steer", "shared operation lock directory")
	id := flags.String("id", "", "subscription ID")
	nodeID := flags.String("node", "", "subscription node ID")
	enabledText := flags.String("enabled", "", "node enabled state for node: 0 or 1")
	if err := flags.Parse(args[1:]); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("subscription subcommands accept flags only")
	}
	if (command == "clean" || command == "node") && (*id == "" || *nodeID == "") {
		return fmt.Errorf("subscription %s requires --id and --node", command)
	}
	if command == "node" && *enabledText != "0" && *enabledText != "1" {
		return errors.New("subscription node requires --enabled 0 or 1")
	}
	if command != "node" && *enabledText != "" {
		return errors.New("--enabled is only accepted by subscription node")
	}
	fail := func(err error) error {
		writeJSON(subscription.ErrorPayloadOf(err))
		return err
	}
	switch command {
	case "status":
		statuses, err := openwrt.ReadSubscriptionStatus(*configPath, *stateDirectory, *nodeDirectory)
		if err != nil {
			return fail(err)
		}
		writeSubscriptionStatuses(statuses)
		return nil
	case "nodes":
		list, err := openwrt.ListSubscriptionNodes(*configPath, *nodeDirectory, *id)
		if err != nil {
			return fail(err)
		}
		writeJSON(list)
		return nil
	}
	// Writers share the Apply lock so validation and the store write see the
	// same Saved state as a concurrent Apply.
	lock, err := acquireApplyLock(*runDirectory)
	if err != nil {
		return fail(err)
	}
	defer lock.Close()
	switch command {
	case "node":
		if err := openwrt.SetSubscriptionNodeEnabled(*configPath, *nodeDirectory, *id, *nodeID, *enabledText == "1"); err != nil {
			return fail(err)
		}
		list, err := openwrt.ListSubscriptionNodes(*configPath, *nodeDirectory, "")
		if err != nil {
			return fail(err)
		}
		writeJSON(list)
		return nil
	case "clean":
		if err := openwrt.CleanSubscriptionNode(*configPath, *nodeDirectory, *id, *nodeID); err != nil {
			return fail(err)
		}
	default:
		if _, err := openwrt.UpdateConfiguredSubscriptionsWithGeoData(context.Background(), &http.Client{Timeout: 30 * time.Second}, *configPath, *stateDirectory, *nodeDirectory, *seedDirectory, *id); err != nil {
			return fail(err)
		}
	}
	statuses, err := openwrt.ReadSubscriptionStatus(*configPath, *stateDirectory, *nodeDirectory)
	if err != nil {
		return fail(err)
	}
	writeSubscriptionStatuses(statuses)
	return nil
}

func writeSubscriptionStatuses(statuses []openwrt.SubscriptionStatus) {
	writeJSON(struct {
		OK            bool                         `json:"ok"`
		Subscriptions []openwrt.SubscriptionStatus `json:"subscriptions"`
	}{true, statuses})
}

// runMigrate is the internal schema 9 to 10 migration used by the package
// uci-defaults script. It is idempotent and holds the Apply lock.
func runMigrate(args []string) error {
	flags := flag.NewFlagSet("_migrate", flag.ContinueOnError)
	configPath := flags.String("config", "/etc/config/steer", "UCI configuration file")
	stateDirectory := flags.String("state-dir", "/var/lib/steer", "subscription snapshot directory")
	nodeDirectory := flags.String("node-dir", openwrt.DefaultNodeDirectory, "subscription node store directory")
	runDirectory := flags.String("run-dir", "/run/steer", "shared operation lock directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_migrate accepts flags only")
	}
	lock, err := acquireApplyLock(*runDirectory)
	if err != nil {
		return err
	}
	defer lock.Close()
	changed, err := openwrt.Migrate(context.Background(), *configPath, *stateDirectory, *nodeDirectory)
	if err != nil {
		return err
	}
	writeJSON(struct {
		OK      bool `json:"ok"`
		Changed bool `json:"changed"`
	}{true, changed})
	return nil
}

func runGeoCatalog(args []string) error {
	flags := flag.NewFlagSet("geo-catalog", flag.ContinueOnError)
	kind := flags.String("kind", "", "geosite or geoip")
	seedDirectory := flags.String("seed-dir", "/usr/share/steer/geodata-seed", "package-owned Geo seed directory")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("geo-catalog accepts flags only")
	}
	names, err := openwrt.GeoCatalog(*seedDirectory, *kind)
	if err != nil {
		return err
	}
	writeJSON(struct {
		Kind  string   `json:"kind"`
		Names []string `json:"names"`
	}{*kind, names})
	return nil
}

func runCleanup(args []string) error {
	flags := flag.NewFlagSet("cleanup", flag.ContinueOnError)
	nftBinary := flags.String("nft", "/usr/sbin/nft", "nft binary")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("cleanup accepts flags only")
	}
	return openwrt.CleanupPlatform(context.Background(), openwrt.ExecRunner{}, *nftBinary)
}

func writeApplyRecord(runDirectory string, record coreapply.Record) error {
	if err := os.MkdirAll(runDirectory, 0o755); err != nil {
		return fmt.Errorf("create runtime directory for Apply result: %w", err)
	}
	temporary, err := os.CreateTemp(runDirectory, ".last-apply.*")
	if err != nil {
		return fmt.Errorf("create Apply result: %w", err)
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	encoder := json.NewEncoder(temporary)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(record); err != nil {
		temporary.Close()
		return fmt.Errorf("encode Apply result: %w", err)
	}
	if err := temporary.Sync(); err != nil {
		temporary.Close()
		return fmt.Errorf("sync Apply result: %w", err)
	}
	if err := temporary.Close(); err != nil {
		return fmt.Errorf("close Apply result: %w", err)
	}
	if err := os.Rename(temporaryPath, filepath.Join(runDirectory, "last-apply.json")); err != nil {
		return fmt.Errorf("publish Apply result: %w", err)
	}
	return nil
}

// loadIntent returns the complete Saved Intent (UCI plus stored subscription
// nodes). Subscription nodes written into UCI are reported as validation
// errors, everything else that prevents loading as DECODE_FAILED.
func loadIntent(path, nodeDirectory string) (model.Intent, model.Validation) {
	value, err := openwrt.LoadSaved(path, nodeDirectory)
	var configErr subscription.ConfigError
	if errors.As(err, &configErr) {
		return model.Intent{}, configErr.Validation
	}
	if err != nil {
		return model.Intent{}, decodeFailure(err.Error())
	}
	return value, model.Validation{OK: true, Errors: []model.Issue{}, Warnings: []model.Issue{}}
}

func decodeFailure(message string) model.Validation {
	return model.Validation{Errors: []model.Issue{{Code: "DECODE_FAILED", ObjectType: "uci", Message: message}}, Warnings: []model.Issue{}}
}

func writeJSON(value any) {
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetEscapeHTML(false)
	encoder.SetIndent("", "  ")
	_ = encoder.Encode(value)
}

func usage() error {
	return errors.New("usage: steer version|validate|apply|health|status|probe|subscription|geo-catalog|cleanup [flags]")
}
