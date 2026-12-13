// SPDX-License-Identifier: GPL-3.0-or-later

// Command steerd is Steer's unified Unix Domain Socket control daemon shared
// across OpenWrt (procd), Linux (systemd + steer-qt), and macOS (launchd + SteerApp).
package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"syscall"
	"time"

	coreapply "github.com/gsh20040816/steer/go/internal/apply"
	"github.com/gsh20040816/steer/go/internal/compiler"
	"github.com/gsh20040816/steer/go/internal/daemon"
	model "github.com/gsh20040816/steer/go/internal/intent"
	linuxplatform "github.com/gsh20040816/steer/go/internal/platform/linux"
	macosplatform "github.com/gsh20040816/steer/go/internal/platform/macos"
	openwrtplatform "github.com/gsh20040816/steer/go/internal/platform/openwrt"
	"github.com/gsh20040816/steer/go/internal/subscription"
	"github.com/gsh20040816/steer/go/internal/uistate"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	flags := flag.NewFlagSet("steerd", flag.ContinueOnError)
	platform := flags.String("platform", defaultPlatform(), "target platform: linux, openwrt, or macos")
	socketPath := flags.String("socket", defaultSocketPath(), "Unix socket path")
	group := flags.String("group", defaultGroup(), "authorized Unix socket group (empty = root/same-uid only)")
	configPath := flags.String("config", defaultConfigPath(), "canonical JSON config path")
	runDir := flags.String("run-dir", "", "runtime directory (empty = platform default)")
	stateDir := flags.String("state-dir", "", "state directory (empty = platform default)")
	geoDataDir := flags.String("geodata-dir", "", "geodata seed directory (empty = platform default)")
	if err := flags.Parse(args); err != nil {
		return err
	}

	driver, err := buildDriver(*platform, *configPath, *runDir, *stateDir, *geoDataDir)
	if err != nil {
		return err
	}
	srv, err := daemon.NewServer(daemon.ServerConfig{
		SocketPath:   *socketPath,
		AllowedGroup: *group,
		Driver:       driver,
	})
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	return srv.Serve(ctx)
}

func defaultPlatform() string {
	if runtime.GOOS == "darwin" {
		return "macos"
	}
	return "linux"
}

func defaultSocketPath() string {
	if runtime.GOOS == "darwin" {
		return "/var/run/steer/control.sock"
	}
	return "/run/steer/steer.sock"
}

func defaultGroup() string {
	if runtime.GOOS == "darwin" {
		return "admin"
	}
	return "steer"
}

func defaultConfigPath() string {
	if runtime.GOOS == "darwin" {
		return "/Library/Application Support/Steer/config.json"
	}
	return "/etc/steer/config.json"
}

func buildDriver(platform, configPath, runDir, stateDir, geoDataDir string) (daemon.Driver, error) {
	switch platform {
	case "linux":
		return &linuxDriver{
			configPath: configPath,
			opts: linuxplatform.BackendOptions{
				RunDirectory: runDir, StateDirectory: stateDir, GeoDataDirectory: geoDataDir,
			},
		}, nil
	case "openwrt":
		return &openwrtDriver{
			configPath: configPath,
			opts: openwrtplatform.BackendOptions{
				RunDirectory: runDir, StateDirectory: stateDir, GeoDataDirectory: geoDataDir,
			},
		}, nil
	case "macos":
		return &macosDriver{
			configPath: configPath,
			opts: macosplatform.BackendOptions{
				RunDirectory: runDir, StateDirectory: stateDir, GeoDataDirectory: geoDataDir,
			},
		}, nil
	default:
		return nil, fmt.Errorf("unsupported platform %q (expected linux, openwrt, or macos)", platform)
	}
}

func readFileWithDigest(path string) ([]byte, string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, "", err
	}
	return data, daemon.DigestBytes(data), nil
}

func writeFileAtomic(path string, data []byte) (string, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return "", err
	}
	f, err := os.CreateTemp(dir, ".steer-config-*")
	if err != nil {
		return "", err
	}
	tmp := f.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmp)
		}
	}()
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return "", err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return "", err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return "", err
	}
	if err := f.Close(); err != nil {
		return "", err
	}
	if err := os.Rename(tmp, path); err != nil {
		return "", err
	}
	cleanup = false
	return daemon.DigestBytes(data), nil
}

func driverDiff(
	readConfig func() ([]byte, string, error),
	candidate *model.Intent,
	active *model.Intent,
	nodeDir string,
	compilerOpts func(model.Intent) compiler.Options,
) (uistate.IntentDiff, error) {
	var cand model.Intent
	if candidate != nil {
		cand = *candidate
	} else {
		doc, _, err := readConfig()
		if err != nil {
			return uistate.IntentDiff{}, err
		}
		decoded, err := model.DecodeJSON(bytes.NewReader(doc))
		if err != nil {
			return uistate.IntentDiff{}, fmt.Errorf("decode saved intent: %w", err)
		}
		cand = decoded
	}
	if nodeDir != "" {
		if attached, err := subscription.Attach(cand, subscription.NodeStore{Directory: nodeDir}); err == nil {
			cand = attached
		}
	}
	return uistate.BuildDiff(active, cand, compilerOpts(cand)), nil
}

// --- Linux Driver ---

type linuxDriver struct {
	configPath string
	opts       linuxplatform.BackendOptions
}

func (d *linuxDriver) stateDirectory() string {
	if d.opts.StateDirectory != "" {
		return d.opts.StateDirectory
	}
	return linuxplatform.NewBackend(nil, model.Intent{}, d.opts).CompilerOptions().StateDirectory
}

func (d *linuxDriver) complete(v model.Intent) (model.Intent, error) {
	v, _ = subscription.PruneOrphanPolicyObjects(v)
	stateDir := d.stateDirectory()
	if stateDir == "" {
		return v, nil
	}
	return linuxplatform.SavedStore(d.configPath, stateDir).Complete(v)
}

func (d *linuxDriver) ReadConfig() ([]byte, string, error) { return readFileWithDigest(d.configPath) }
func (d *linuxDriver) WriteConfig(doc []byte) (string, error) {
	return writeFileAtomic(d.configPath, doc)
}
func (d *linuxDriver) Validate(v model.Intent) model.Validation {
	completed, err := d.complete(v)
	var valErr linuxplatform.ValidationError
	if errors.As(err, &valErr) {
		return valErr.Validation
	}
	if err != nil {
		return model.Validation{Errors: []model.Issue{{Code: "DECODE_FAILED", ObjectType: "steer", Message: err.Error()}}, Warnings: []model.Issue{}}
	}
	return linuxplatform.ValidateWithGeoDataDirectory(completed, d.opts.GeoDataDirectory)
}
func (d *linuxDriver) Apply(ctx context.Context, v model.Intent) (coreapply.Result, error) {
	completed, err := d.complete(v)
	if err != nil {
		return coreapply.Result{}, err
	}
	backend := linuxplatform.NewBackend(nil, completed, d.opts)
	res, runErr := coreapply.Run(ctx, completed, backend.CompilerOptions(), backend)
	if runErr == nil {
		_ = linuxplatform.RemoveOrphanNodes(d.configPath, d.stateDirectory())
	}
	return res, runErr
}
func (d *linuxDriver) Status(ctx context.Context) (any, error) {
	return linuxplatform.ReadStatus(ctx, nil, d.opts), nil
}
func (d *linuxDriver) Probe(_ context.Context, _ daemon.Request) (any, error) {
	return nil, errors.New("probe via steerd is not yet wired for linux")
}
func (d *linuxDriver) Diff(_ context.Context, candidate *model.Intent) (uistate.IntentDiff, error) {
	stateDir := d.stateDirectory()
	return driverDiff(d.ReadConfig, candidate, linuxplatform.ReadActiveIntent(d.opts), subscription.NodeDirectory(stateDir), func(v model.Intent) compiler.Options {
		return linuxplatform.NewBackend(nil, v, d.opts).CompilerOptions()
	})
}
func (d *linuxDriver) SubscriptionStatuses() ([]subscription.Status, error) {
	return linuxplatform.ReadSubscriptionStatus(d.configPath, d.stateDirectory())
}
func (d *linuxDriver) SubscriptionNodes(id string) (subscription.NodeList, error) {
	return linuxplatform.ListSubscriptionNodes(d.configPath, d.stateDirectory(), id)
}
func (d *linuxDriver) UpdateSubscriptions(ctx context.Context, id string) ([]subscription.Status, error) {
	stateDir := d.stateDirectory()
	if _, err := linuxplatform.UpdateConfiguredSubscriptionsWithGeoData(ctx, &http.Client{Timeout: 30 * time.Second}, d.configPath, stateDir, d.opts.GeoDataDirectory, id); err != nil {
		return nil, err
	}
	return linuxplatform.ReadSubscriptionStatus(d.configPath, stateDir)
}

// --- OpenWrt Driver ---

type openwrtDriver struct {
	configPath string
	opts       openwrtplatform.BackendOptions
}

func (d *openwrtDriver) stateDirectory() string {
	if d.opts.StateDirectory != "" {
		return d.opts.StateDirectory
	}
	return "/var/lib/steer"
}

func (d *openwrtDriver) complete(v model.Intent) (model.Intent, error) {
	v, _ = subscription.PruneOrphanPolicyObjects(v)
	return subscription.Attach(v, subscription.NodeStore{Directory: openwrtplatform.DefaultNodeDirectory})
}

func (d *openwrtDriver) ReadConfig() ([]byte, string, error) {
	raw, err := os.ReadFile(d.configPath)
	if err != nil {
		return nil, "", err
	}
	if _, decErr := model.DecodeJSON(bytes.NewReader(raw)); decErr == nil {
		return raw, daemon.DigestBytes(raw), nil
	}
	decoded, err := openwrtplatform.DecodeBytes(raw)
	if err != nil {
		return nil, "", err
	}
	var buf bytes.Buffer
	if err := model.EncodeJSON(&buf, decoded); err != nil {
		return nil, "", err
	}
	return buf.Bytes(), daemon.DigestBytes(raw), nil
}

func (d *openwrtDriver) WriteConfig(doc []byte) (string, error) {
	if filepath.Clean(d.configPath) == "/etc/config/steer" {
		return "", errors.New("refusing to overwrite OpenWrt UCI file /etc/config/steer with canonical JSON; pass a JSON --config path")
	}
	return writeFileAtomic(d.configPath, doc)
}
func (d *openwrtDriver) Validate(v model.Intent) model.Validation {
	completed, err := d.complete(v)
	var cfgErr subscription.ConfigError
	if errors.As(err, &cfgErr) {
		return cfgErr.Validation
	}
	if err != nil {
		return model.Validation{Errors: []model.Issue{{Code: "DECODE_FAILED", ObjectType: "steer", Message: err.Error()}}, Warnings: []model.Issue{}}
	}
	return openwrtplatform.ValidateWithGeoDataDirectory(completed, d.opts.GeoDataDirectory)
}
func (d *openwrtDriver) loadSavedAndFormat() (model.Intent, string, bool, error) {
	raw, err := os.ReadFile(d.configPath)
	if err != nil {
		return model.Intent{}, "", false, err
	}
	digest := daemon.DigestBytes(raw)
	isJSON := false
	var cfg model.Intent
	if decodedJSON, decErr := model.DecodeJSON(bytes.NewReader(raw)); decErr == nil {
		cfg = decodedJSON
		isJSON = true
	} else {
		decodedUCI, uciErr := openwrtplatform.DecodeBytes(raw)
		if uciErr != nil {
			return model.Intent{}, "", false, uciErr
		}
		cfg = decodedUCI
	}
	cfg, _ = subscription.PruneOrphanPolicyObjects(cfg)
	saved, err := subscription.Attach(cfg, subscription.NodeStore{Directory: openwrtplatform.DefaultNodeDirectory})
	if err != nil {
		return model.Intent{}, "", isJSON, err
	}
	return saved, digest, isJSON, nil
}

func (d *openwrtDriver) Apply(ctx context.Context, v model.Intent) (coreapply.Result, error) {
	completed, err := d.complete(v)
	if err != nil {
		return coreapply.Result{}, err
	}
	backend := openwrtplatform.NewBackend(nil, completed, d.opts)
	res, runErr := coreapply.Run(ctx, completed, backend.CompilerOptions(), backend)
	if runErr == nil {
		if raw, readErr := os.ReadFile(d.configPath); readErr == nil {
			if cfg, decErr := model.DecodeJSON(bytes.NewReader(raw)); decErr == nil {
				if pruned, changed := subscription.PruneOrphanPolicyObjects(cfg); changed {
					var buf bytes.Buffer
					if model.EncodeJSON(&buf, pruned) == nil {
						_, _ = d.WriteConfig(buf.Bytes())
					}
				}
				_ = (subscription.NodeStore{Directory: openwrtplatform.DefaultNodeDirectory}).RemoveOrphans(cfg.Subscriptions)
			} else {
				_ = openwrtplatform.RemoveOrphanNodes(d.configPath, openwrtplatform.DefaultNodeDirectory)
			}
		}
	}
	return res, runErr
}
func (d *openwrtDriver) Status(ctx context.Context) (any, error) {
	return openwrtplatform.ReadStatus(ctx, nil, d.opts.RunDirectory, d.opts.NFTBinary), nil
}
func (d *openwrtDriver) Probe(_ context.Context, _ daemon.Request) (any, error) {
	return nil, errors.New("probe via steerd is not yet wired for openwrt")
}
func (d *openwrtDriver) Diff(_ context.Context, candidate *model.Intent) (uistate.IntentDiff, error) {
	runDir := d.opts.RunDirectory
	if runDir == "" {
		runDir = "/run/steer"
	}
	return driverDiff(d.ReadConfig, candidate, openwrtplatform.ReadActiveIntent(runDir), openwrtplatform.DefaultNodeDirectory, func(v model.Intent) compiler.Options {
		return openwrtplatform.NewBackend(nil, v, d.opts).CompilerOptions()
	})
}
func (d *openwrtDriver) SubscriptionStatuses() ([]subscription.Status, error) {
	saved, _, _, err := d.loadSavedAndFormat()
	if err != nil {
		return nil, err
	}
	return subscription.Statuses(saved, d.stateDirectory()), nil
}
func (d *openwrtDriver) SubscriptionNodes(id string) (subscription.NodeList, error) {
	saved, _, _, err := d.loadSavedAndFormat()
	if err != nil {
		return subscription.NodeList{}, err
	}
	return subscription.ListNodes(saved, id)
}
func (d *openwrtDriver) UpdateSubscriptions(ctx context.Context, id string) ([]subscription.Status, error) {
	stateDir := d.stateDirectory()
	saved, expectedDigest, isJSON, err := d.loadSavedAndFormat()
	if err != nil {
		return nil, err
	}
	if !isJSON {
		if _, err := openwrtplatform.UpdateConfiguredSubscriptionsWithGeoData(ctx, &http.Client{Timeout: 30 * time.Second}, d.configPath, stateDir, openwrtplatform.DefaultNodeDirectory, d.opts.GeoDataDirectory, id); err != nil {
			return nil, err
		}
		return d.SubscriptionStatuses()
	}
	store := subscription.NodeStore{Directory: openwrtplatform.DefaultNodeDirectory}
	validateFn := func(v model.Intent) model.Validation {
		return openwrtplatform.ValidateWithGeoDataDirectory(v, d.opts.GeoDataDirectory)
	}
	if _, err := subscription.UpdateWithOptions(ctx, &http.Client{Timeout: 30 * time.Second}, saved, store, stateDir, id, validateFn, subscription.UpdateOptions{
		AllowWireGuard: false,
		AvailableGeo:   subscription.AvailableGeoFromDirectory(d.opts.GeoDataDirectory),
		SaveConfig: func(cfg model.Intent) error {
			_, currentDigest, readErr := readFileWithDigest(d.configPath)
			if readErr != nil {
				return readErr
			}
			if currentDigest != expectedDigest {
				return errors.New("configuration revision conflict during subscription refresh")
			}
			var buf bytes.Buffer
			if encErr := model.EncodeJSON(&buf, cfg); encErr != nil {
				return encErr
			}
			_, writeErr := d.WriteConfig(buf.Bytes())
			return writeErr
		},
	}); err != nil {
		return nil, err
	}
	return d.SubscriptionStatuses()
}

// --- macOS Driver ---

type macosDriver struct {
	configPath string
	opts       macosplatform.BackendOptions
}

func (d *macosDriver) stateDirectory() string {
	if d.opts.StateDirectory != "" {
		return d.opts.StateDirectory
	}
	return macosplatform.NewBackend(nil, model.Intent{}, d.opts).CompilerOptions().StateDirectory
}

func (d *macosDriver) complete(v model.Intent) (model.Intent, error) {
	v, _ = subscription.PruneOrphanPolicyObjects(v)
	stateDir := d.stateDirectory()
	if stateDir == "" {
		return v, nil
	}
	return macosplatform.SavedStore(d.configPath, stateDir).Complete(v)
}

func (d *macosDriver) ReadConfig() ([]byte, string, error) { return readFileWithDigest(d.configPath) }
func (d *macosDriver) WriteConfig(doc []byte) (string, error) {
	return writeFileAtomic(d.configPath, doc)
}
func (d *macosDriver) Validate(v model.Intent) model.Validation {
	completed, err := d.complete(v)
	var valErr macosplatform.ValidationError
	if errors.As(err, &valErr) {
		return valErr.Validation
	}
	if err != nil {
		return model.Validation{Errors: []model.Issue{{Code: "DECODE_FAILED", ObjectType: "steer", Message: err.Error()}}, Warnings: []model.Issue{}}
	}
	return macosplatform.ValidateWithGeoDataDirectory(completed, d.opts.GeoDataDirectory)
}
func (d *macosDriver) Apply(ctx context.Context, v model.Intent) (coreapply.Result, error) {
	completed, err := d.complete(v)
	if err != nil {
		return coreapply.Result{}, err
	}
	backend := macosplatform.NewBackend(nil, completed, d.opts)
	res, runErr := coreapply.Run(ctx, completed, backend.CompilerOptions(), backend)
	if runErr == nil {
		_ = macosplatform.RemoveOrphanNodes(d.configPath, d.stateDirectory())
	}
	return res, runErr
}
func (d *macosDriver) Status(ctx context.Context) (any, error) {
	return macosplatform.NewBackend(nil, model.Intent{}, d.opts).ReadStatus(ctx), nil
}
func (d *macosDriver) Probe(_ context.Context, _ daemon.Request) (any, error) {
	return nil, errors.New("probe via steerd is not yet wired for macos")
}
func (d *macosDriver) Diff(_ context.Context, candidate *model.Intent) (uistate.IntentDiff, error) {
	stateDir := d.stateDirectory()
	return driverDiff(d.ReadConfig, candidate, macosplatform.ReadActiveIntent(d.opts), subscription.NodeDirectory(stateDir), func(v model.Intent) compiler.Options {
		return macosplatform.NewBackend(nil, v, d.opts).CompilerOptions()
	})
}
func (d *macosDriver) SubscriptionStatuses() ([]subscription.Status, error) {
	return macosplatform.ReadSubscriptionStatus(d.configPath, d.stateDirectory())
}
func (d *macosDriver) SubscriptionNodes(id string) (subscription.NodeList, error) {
	return macosplatform.ListSubscriptionNodes(d.configPath, d.stateDirectory(), id)
}
func (d *macosDriver) UpdateSubscriptions(ctx context.Context, id string) ([]subscription.Status, error) {
	stateDir := d.stateDirectory()
	if _, err := macosplatform.UpdateConfiguredSubscriptionsWithGeoData(ctx, &http.Client{Timeout: 30 * time.Second}, d.configPath, stateDir, d.opts.GeoDataDirectory, id); err != nil {
		return nil, err
	}
	return macosplatform.ReadSubscriptionStatus(d.configPath, stateDir)
}
