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
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"syscall"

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

func (d *linuxDriver) ReadConfig() ([]byte, string, error) { return readFileWithDigest(d.configPath) }
func (d *linuxDriver) WriteConfig(doc []byte) (string, error) {
	return writeFileAtomic(d.configPath, doc)
}
func (d *linuxDriver) Validate(v model.Intent) model.Validation {
	return linuxplatform.ValidateWithGeoDataDirectory(v, d.opts.GeoDataDirectory)
}
func (d *linuxDriver) Apply(ctx context.Context, v model.Intent) (coreapply.Result, error) {
	backend := linuxplatform.NewBackend(nil, v, d.opts)
	return coreapply.Run(ctx, v, backend.CompilerOptions(), backend)
}
func (d *linuxDriver) Status(ctx context.Context) (any, error) {
	return linuxplatform.ReadStatus(ctx, nil, d.opts), nil
}
func (d *linuxDriver) Probe(_ context.Context, _ daemon.Request) (any, error) {
	return nil, errors.New("probe via steerd is not yet wired for linux")
}
func (d *linuxDriver) Diff(_ context.Context, candidate *model.Intent) (uistate.IntentDiff, error) {
	stateDir := linuxplatform.NewBackend(nil, model.Intent{}, d.opts).CompilerOptions().StateDirectory
	return driverDiff(d.ReadConfig, candidate, linuxplatform.ReadActiveIntent(d.opts), subscription.NodeDirectory(stateDir), func(v model.Intent) compiler.Options {
		return linuxplatform.NewBackend(nil, v, d.opts).CompilerOptions()
	})
}

// --- OpenWrt Driver ---

type openwrtDriver struct {
	configPath string
	opts       openwrtplatform.BackendOptions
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
	return openwrtplatform.ValidateWithGeoDataDirectory(v, d.opts.GeoDataDirectory)
}
func (d *openwrtDriver) Apply(ctx context.Context, v model.Intent) (coreapply.Result, error) {
	backend := openwrtplatform.NewBackend(nil, v, d.opts)
	return coreapply.Run(ctx, v, backend.CompilerOptions(), backend)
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

// --- macOS Driver ---

type macosDriver struct {
	configPath string
	opts       macosplatform.BackendOptions
}

func (d *macosDriver) ReadConfig() ([]byte, string, error) { return readFileWithDigest(d.configPath) }
func (d *macosDriver) WriteConfig(doc []byte) (string, error) {
	return writeFileAtomic(d.configPath, doc)
}
func (d *macosDriver) Validate(v model.Intent) model.Validation {
	return macosplatform.ValidateWithGeoDataDirectory(v, d.opts.GeoDataDirectory)
}
func (d *macosDriver) Apply(ctx context.Context, v model.Intent) (coreapply.Result, error) {
	backend := macosplatform.NewBackend(nil, v, d.opts)
	return coreapply.Run(ctx, v, backend.CompilerOptions(), backend)
}
func (d *macosDriver) Status(ctx context.Context) (any, error) {
	return macosplatform.NewBackend(nil, model.Intent{}, d.opts).ReadStatus(ctx), nil
}
func (d *macosDriver) Probe(_ context.Context, _ daemon.Request) (any, error) {
	return nil, errors.New("probe via steerd is not yet wired for macos")
}
func (d *macosDriver) Diff(_ context.Context, candidate *model.Intent) (uistate.IntentDiff, error) {
	stateDir := macosplatform.NewBackend(nil, model.Intent{}, d.opts).CompilerOptions().StateDirectory
	return driverDiff(d.ReadConfig, candidate, macosplatform.ReadActiveIntent(d.opts), subscription.NodeDirectory(stateDir), func(v model.Intent) compiler.Options {
		return macosplatform.NewBackend(nil, v, d.opts).CompilerOptions()
	})
}
