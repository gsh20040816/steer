// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	stdjson "encoding/json"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/probe"
	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/experimental/deprecated"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	singjson "github.com/sagernet/sing/common/json"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/filemanager"
)

type noopDeprecatedManager struct{}

func (noopDeprecatedManager) ReportDeprecated(_ deprecated.Note) {}

func newBoxBaseContext(workingDir string, platform adapter.PlatformInterface) context.Context {
	tempDir := os.TempDir()
	if workingDir == "" {
		workingDir = tempDir
	}
	ctx := context.Background()
	ctx = filemanager.WithDefault(ctx, workingDir, tempDir, os.Getuid(), os.Getgid())
	ctx = box.Context(
		ctx,
		include.InboundRegistry(),
		include.OutboundRegistry(),
		include.EndpointRegistry(),
		neDNSRegistry(),
		include.ServiceRegistry(),
		include.CertificateProviderRegistry(),
	)
	service.MustRegister[deprecated.Manager](ctx, noopDeprecatedManager{})
	if platform != nil {
		ctx = service.ContextWith[adapter.PlatformInterface](ctx, platform)
	}
	return ctx
}

func parseSingBoxOptions(ctx context.Context, raw []byte) (option.Options, error) {
	parsed, err := singjson.UnmarshalExtendedContext[option.Options](ctx, raw)
	if err != nil {
		return option.Options{}, fmt.Errorf("decode sing-box configuration: %w", err)
	}
	return parsed, nil
}

// CheckSingBoxConfig validates a compiled sing-box JSON document in-process
// using the embedded sing-box registries without opening sockets or utun.
func CheckSingBoxConfig(raw []byte, workingDir string) error {
	baseCtx := newBoxBaseContext(workingDir, &checkPlatformStub{})
	opts, err := parseSingBoxOptions(baseCtx, raw)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(baseCtx)
	defer cancel()
	instance, err := box.New(box.Options{
		Context: ctx,
		Options: opts,
	})
	if err == nil {
		_ = instance.Close()
	}
	return err
}

type boxEngine struct {
	runContext context.Context
	dnsRouter  adapter.DNSRouter
	// Immutable bytes accepted by this instance, including final WG and API addresses.
	configInput  []byte
	initialExits *startupSelectionCache
	box          *box.Box
	cancel       context.CancelFunc
}

func (e *boxEngine) Close() {
	if e == nil {
		return
	}
	if e.box != nil {
		_ = e.box.Close()
		e.box = nil
	}
	if e.cancel != nil {
		e.cancel()
		e.cancel = nil
	}
}

func startSingBoxEngine(raw []byte, workingDir string, platform adapter.PlatformInterface, logWriter *logBuffer) (*boxEngine, error) {
	return startSingBoxWithExits(raw, workingDir, platform, logWriter, nil)
}

func startSingBoxWithExits(raw []byte, workingDir string, platform adapter.PlatformInterface, logWriter *logBuffer, initialExits map[string]string) (*boxEngine, error) {
	baseCtx := newBoxBaseContext(workingDir, platform)
	opts, err := parseSingBoxOptions(baseCtx, raw)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(baseCtx)
	boxOpts := box.Options{
		Context: ctx,
		Options: opts,
	}
	if logWriter != nil {
		boxOpts.PlatformLogWriter = logWriter
	}
	instance, err := box.New(boxOpts)
	if err != nil {
		cancel()
		return nil, fmt.Errorf("create sing-box instance: %w", err)
	}
	overlay, err := startWithExits(ctx, instance, initialExits)
	if err != nil {
		_ = instance.Close()
		cancel()
		return nil, fmt.Errorf("start sing-box instance: %w", err)
	}
	return &boxEngine{box: instance, cancel: cancel, configInput: raw, initialExits: overlay, runContext: ctx, dnsRouter: service.FromContext[adapter.DNSRouter](ctx)}, nil
}

func allocateLoopbackPort() (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, fmt.Errorf("allocate loopback port: %w", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port, nil
}

func allocateClashLoopbackAddr() (string, error) {
	if ln, err := net.Listen("tcp", compiler.DefaultClashAPIListen); err == nil {
		_ = ln.Close()
		return compiler.DefaultClashAPIListen, nil
	}
	port, err := allocateLoopbackPort()
	if err != nil {
		return "", err
	}
	return net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), nil
}

// overrideClashAPIAddress mutates the caller's disposable sing-box config map
// with an available loopback Clash API controller address and encodes it.
func overrideClashAPIAddress(doc map[string]any) (string, []byte, error) {
	addr, err := allocateClashLoopbackAddr()
	if err != nil {
		return "", nil, err
	}
	exp, _ := doc["experimental"].(map[string]any)
	if exp == nil {
		exp = map[string]any{}
		doc["experimental"] = exp
	}
	exp["clash_api"] = map[string]any{"external_controller": addr}
	encoded, err := stdjson.Marshal(doc)
	if err != nil {
		return "", nil, err
	}
	return addr, encoded, nil
}

// RunInProcessProbe measures a single node or route chain by starting an
// isolated loopback mixed-proxy sing-box instance in-process and tearing it
// down immediately after the HTTP probe completes.
func RunInProcessProbe(
	ctx context.Context,
	bootstrap model.Bootstrap,
	outbounds []any,
	finalTag, scope, objectID, kind, target string,
	download bool,
) (probe.Report, error) {
	port, err := allocateLoopbackPort()
	if err != nil {
		return probe.Report{}, err
	}
	listenAddr := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))

	routeConfig := map[string]any{
		"final": finalTag,
		"default_domain_resolver": map[string]any{
			"server":   compiler.BootstrapDNSServerTag,
			"strategy": bootstrap.Strategy,
		},
	}
	if phys := detectPrimaryPhysicalInterface(); phys != nil && phys.Name != "" {
		routeConfig["default_interface"] = phys.Name
	} else {
		routeConfig["auto_detect_interface"] = true
	}

	tempDoc := map[string]any{
		"log": map[string]any{"level": "error"},
		"dns": map[string]any{
			"servers": []any{map[string]any{
				"type":        bootstrap.Protocol,
				"tag":         compiler.BootstrapDNSServerTag,
				"server":      bootstrap.Server,
				"server_port": bootstrap.ServerPort,
			}},
		},
		"inbounds": []any{map[string]any{
			"type":        "mixed",
			"tag":         "test-in",
			"listen":      "127.0.0.1",
			"listen_port": port,
		}},
		"outbounds": outbounds,
		"route":     routeConfig,
	}
	raw, err := stdjson.Marshal(tempDoc)
	if err != nil {
		return probe.Report{}, err
	}
	probeLogs := newLogBuffer(64, "")
	engine, err := startSingBoxEngine(raw, os.TempDir(), nil, probeLogs)
	if err != nil {
		return probe.Report{}, fmt.Errorf("start temporary probe instance: %w", err)
	}
	defer engine.Close()

	// sing-box's mixed listener binds and calls net.Listen synchronously inside Start().
	proxyURL, _ := url.Parse("http://" + listenAddr)
	report := probe.Run(ctx, probe.HTTPClient(proxyURL, download), scope, objectID, kind, target, download)
	engine.Close()
	if !report.OK {
		if lines := probeLogs.Snapshot(10); len(lines) > 0 {
			report.Error = "temporary sing-box: " + strings.Join(lines, "; ")
		}
	}
	return report, nil
}

// basePlatformStub provides default unsupported/no-op implementations for
// adapter.PlatformInterface methods unused by Steer on macOS NE.
type basePlatformStub struct{}

func (basePlatformStub) Initialize(_ adapter.NetworkManager) error   { return nil }
func (basePlatformStub) UsePlatformAutoDetectInterfaceControl() bool { return false }
func (basePlatformStub) AutoDetectInterfaceControl(_ int) error      { return nil }
func (basePlatformStub) UsePlatformInterface() bool                  { return false }
func (basePlatformStub) OpenInterface(_ *tun.Options, _ option.TunPlatformOptions) (tun.Tun, error) {
	return nil, os.ErrInvalid
}
func (basePlatformStub) ProcessPlatformOptions(_ option.TunPlatformOptions) error { return nil }
func (basePlatformStub) UsePlatformDefaultInterfaceMonitor() bool                 { return true }
func (basePlatformStub) CreateDefaultInterfaceMonitor(_ logger.Logger) tun.DefaultInterfaceMonitor {
	return noopInterfaceMonitor{}
}
func (basePlatformStub) UsePlatformNetworkInterfaces() bool { return false }
func (basePlatformStub) NetworkInterfaces() ([]adapter.NetworkInterface, error) {
	return nil, os.ErrInvalid
}
func (basePlatformStub) UnderNetworkExtension() bool              { return true }
func (basePlatformStub) NetworkExtensionIncludeAllNetworks() bool { return false }
func (basePlatformStub) ClearDNSCache()                           {}
func (basePlatformStub) RequestPermissionForWIFIState() error     { return nil }
func (basePlatformStub) ReadWIFIState(_ context.Context) adapter.WIFIState {
	return adapter.WIFIState{}
}
func (basePlatformStub) UsePlatformConnectionOwnerFinder() bool { return false }
func (basePlatformStub) FindConnectionOwner(_ *adapter.FindConnectionOwnerRequest) (*adapter.ConnectionOwner, error) {
	return nil, os.ErrInvalid
}
func (basePlatformStub) UsePlatformWIFIMonitor() bool                   { return false }
func (basePlatformStub) UsePlatformNotification() bool                  { return false }
func (basePlatformStub) SendNotification(_ *adapter.Notification) error { return nil }
func (basePlatformStub) CancelNotification(_ string, _ int32) error     { return nil }
func (basePlatformStub) MyInterfaceAddress() []netip.Addr               { return nil }
func (basePlatformStub) UsePlatformNeighborResolver() bool              { return false }
func (basePlatformStub) StartNeighborMonitor(_ adapter.NeighborUpdateListener) error {
	return os.ErrInvalid
}
func (basePlatformStub) CloseNeighborMonitor(_ adapter.NeighborUpdateListener) error { return nil }
func (basePlatformStub) UsePlatformShell() bool                                      { return false }
func (basePlatformStub) CheckPlatformShell() error                                   { return os.ErrInvalid }
func (basePlatformStub) OpenShellSession(_ *adapter.PlatformUser, _ string, _ []string, _ string, _, _ int32) (adapter.ShellSession, error) {
	return nil, os.ErrInvalid
}
func (basePlatformStub) LookupUser(_ string) (*adapter.PlatformUser, error) {
	return nil, os.ErrInvalid
}
func (basePlatformStub) LookupSFTPServer() (string, error)     { return "", os.ErrInvalid }
func (basePlatformStub) ReadSystemSSHHostKey() ([]byte, error) { return nil, os.ErrInvalid }
func (basePlatformStub) TailscaleHostname() string             { return "" }
func (basePlatformStub) UsePlatformBridge() bool               { return false }
func (basePlatformStub) CreateBridge(_ adapter.BridgeOptions) (adapter.BridgeSession, error) {
	return nil, os.ErrInvalid
}

type checkPlatformStub struct {
	basePlatformStub
}

func (checkPlatformStub) UsePlatformAutoDetectInterfaceControl() bool { return true }

type noopInterfaceMonitor struct{}

func (noopInterfaceMonitor) Start() error                         { return nil }
func (noopInterfaceMonitor) Close() error                         { return nil }
func (noopInterfaceMonitor) DefaultInterface() *control.Interface { return nil }
func (noopInterfaceMonitor) OverrideAndroidVPN() bool             { return false }
func (noopInterfaceMonitor) AndroidVPNEnabled() bool              { return false }
func (noopInterfaceMonitor) RegisterCallback(_ tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	return nil
}
func (noopInterfaceMonitor) UnregisterCallback(_ *list.Element[tun.DefaultInterfaceUpdateCallback]) {}
func (noopInterfaceMonitor) RegisterMyInterface(_ string)                                           {}
func (noopInterfaceMonitor) MyInterfaces() []string                                                 { return nil }
