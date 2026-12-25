//go:build darwin

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"syscall"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/logger"
	"github.com/sagernet/sing/common/x/list"
	"github.com/steer-org/steer/go/internal/smartswitch"
	"golang.org/x/sys/unix"
)

const (
	utunControlName = "com.apple.net.utun_control"
	sysprotoControl = 2
	utunOptIfname   = 2
)

var excludedPhysicalPrefixes = []string{
	"utun", "lo", "awdl", "nan", "llw", "p2p", "anpi", "bridge", "ap", "gif", "stf",
}

// findTunnelFileDescriptor locates the kernel utun control socket owned by
// NEPacketTunnelProvider using Darwin public <sys/kern_control.h> inspection.
func findTunnelFileDescriptor() int {
	ctlInfo := &unix.CtlInfo{}
	copy(ctlInfo.Name[:], utunControlName)
	for fd := 0; fd < 1024; fd++ {
		addr, err := unix.Getpeername(fd)
		if err != nil {
			continue
		}
		addrCTL, ok := addr.(*unix.SockaddrCtl)
		if !ok {
			continue
		}
		if ctlInfo.Id == 0 {
			if err := unix.IoctlCtlInfo(fd, ctlInfo); err != nil {
				continue
			}
		}
		if addrCTL.ID == ctlInfo.Id {
			return fd
		}
	}
	return -1
}

func queryTunName(fd int) (string, error) {
	if fd < 0 {
		return "", fmt.Errorf("invalid utun file descriptor %d", fd)
	}
	name, err := unix.GetsockoptString(fd, sysprotoControl, utunOptIfname)
	if err != nil {
		return "", fmt.Errorf("query UTUN_OPT_IFNAME on fd %d: %w", fd, err)
	}
	return strings.TrimRight(name, "\x00"), nil
}

var _ adapter.PlatformInterface = (*NEPlatformInterface)(nil)

type NEPlatformInterface struct {
	basePlatformStub
	mu             sync.RWMutex
	masterTunFD    int
	tunName        string
	tunAddresses   []netip.Addr
	networkManager adapter.NetworkManager
	monitor        *neInterfaceMonitor
}

func NewNEPlatformInterface() *NEPlatformInterface {
	return &NEPlatformInterface{
		masterTunFD: -1,
		monitor:     &neInterfaceMonitor{},
	}
}

func (p *NEPlatformInterface) Initialize(networkManager adapter.NetworkManager) error {
	p.mu.Lock()
	p.networkManager = networkManager
	p.mu.Unlock()
	return nil
}

func (p *NEPlatformInterface) UsePlatformInterface() bool {
	return true
}

func (p *NEPlatformInterface) OpenInterface(options *tun.Options, _ option.TunPlatformOptions) (tun.Tun, error) {
	p.mu.RLock()
	masterFD := p.masterTunFD
	configuredName := p.tunName
	p.mu.RUnlock()

	if masterFD < 0 {
		masterFD = findTunnelFileDescriptor()
		if masterFD < 0 {
			return nil, fmt.Errorf("unable to locate NEPacketTunnelProvider utun file descriptor")
		}
	}
	if configuredName == "" {
		name, err := queryTunName(masterFD)
		if err != nil {
			return nil, err
		}
		configuredName = name
	}
	dupFD, err := syscall.Dup(masterFD)
	if err != nil {
		return nil, fmt.Errorf("dup utun fd %d: %w", masterFD, err)
	}
	options.Name = configuredName
	options.FileDescriptor = dupFD
	p.monitor.RegisterMyInterface(configuredName)

	addrs := make([]netip.Addr, 0, len(options.Inet4Address)+len(options.Inet6Address))
	for _, pref := range options.Inet4Address {
		addrs = append(addrs, pref.Addr())
	}
	for _, pref := range options.Inet6Address {
		addrs = append(addrs, pref.Addr())
	}

	p.mu.Lock()
	p.masterTunFD = masterFD
	p.tunName = configuredName
	p.tunAddresses = addrs
	p.mu.Unlock()

	tunIf, err := tun.New(*options)
	if err != nil {
		_ = syscall.Close(dupFD)
		return nil, err
	}
	return tunIf, nil
}

func (p *NEPlatformInterface) CreateDefaultInterfaceMonitor(_ logger.Logger) tun.DefaultInterfaceMonitor {
	return p.monitor
}

func (p *NEPlatformInterface) UpdateDefaultInterface(name string, index int) bool {
	p.mu.RLock()
	nm := p.networkManager
	p.mu.RUnlock()
	return p.monitor.Update(name, index, nm)
}

func (p *NEPlatformInterface) WANInfo() smartswitch.WANInfo {
	if iface := p.monitor.DefaultInterface(); iface != nil {
		info := smartswitch.WANInfo{Interface: iface.Name}
		for _, prefix := range iface.Addresses {
			addr := prefix.Addr().Unmap()
			if addr.IsLoopback() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() || addr.IsMulticast() {
				continue
			}
			info.IPs = append(info.IPs, addr.String())
			info.CIDRs = append(info.CIDRs, prefix.Masked().String())
		}
		if len(info.IPs) > 0 || info.Interface != "" {
			return info
		}
	}
	return smartswitch.ReadInterfaceWANInfo("")
}

func (p *NEPlatformInterface) MyInterfaceAddress() []netip.Addr {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return append([]netip.Addr(nil), p.tunAddresses...)
}

type neInterfaceMonitor struct {
	mu           sync.Mutex
	defaultIface *control.Interface
	myInterfaces []string
	callbacks    list.List[tun.DefaultInterfaceUpdateCallback]
}

func (m *neInterfaceMonitor) Start() error             { return nil }
func (m *neInterfaceMonitor) Close() error             { return nil }
func (m *neInterfaceMonitor) OverrideAndroidVPN() bool { return false }
func (m *neInterfaceMonitor) AndroidVPNEnabled() bool  { return false }

func (m *neInterfaceMonitor) DefaultInterface() *control.Interface {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.defaultIface
}

func (m *neInterfaceMonitor) RegisterCallback(callback tun.DefaultInterfaceUpdateCallback) *list.Element[tun.DefaultInterfaceUpdateCallback] {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.callbacks.PushBack(callback)
}

func (m *neInterfaceMonitor) UnregisterCallback(element *list.Element[tun.DefaultInterfaceUpdateCallback]) {
	if element == nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.callbacks.Remove(element)
}

func (m *neInterfaceMonitor) RegisterMyInterface(interfaceName string) {
	if interfaceName == "" {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if !slices.Contains(m.myInterfaces, interfaceName) {
		m.myInterfaces = append(m.myInterfaces, interfaceName)
	}
}

func (m *neInterfaceMonitor) MyInterfaces() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.myInterfaces...)
}

// Update records the authoritative physical WAN interface reported by Swift's
// NWPathMonitor without overriding an empty/offline state with heuristics.
// It reports whether the active interface or its addresses actually changed.
func (m *neInterfaceMonitor) Update(name string, index int, nm adapter.NetworkManager) bool {
	if nm != nil {
		_ = nm.UpdateInterfaces()
	}
	var next *control.Interface
	if name != "" && index > 0 {
		next = resolveControlInterface(name, index)
	}

	return m.publish(next)
}

// Keep the monitor's snapshots immutable. DHCP renewals and moving between
// Wi-Fi networks can replace addresses without changing the interface ID.
func (m *neInterfaceMonitor) publish(next *control.Interface) bool {
	m.mu.Lock()
	prev := m.defaultIface
	changed := (prev == nil) != (next == nil) || (prev != nil && next != nil &&
		(prev.Index != next.Index || prev.Name != next.Name || prev.MTU != next.MTU ||
			!slices.Equal(prev.Addresses, next.Addresses)))
	m.defaultIface = next
	var cbs []tun.DefaultInterfaceUpdateCallback
	if changed {
		cbs = m.callbacks.Array()
	}
	m.mu.Unlock()

	for _, cb := range cbs {
		cb(next, 0)
	}
	return changed
}

func resolveControlInterface(name string, index int) *control.Interface {
	iface, err := net.InterfaceByIndex(index)
	if (err != nil || iface == nil || iface.Name != name) && name != "" {
		iface, err = net.InterfaceByName(name)
	}
	if err != nil || iface == nil {
		return nil
	}
	var prefixes []netip.Prefix
	if addrs, addrErr := iface.Addrs(); addrErr == nil {
		for _, a := range addrs {
			if ipNet, ok := a.(*net.IPNet); ok {
				if addr, ok := netip.AddrFromSlice(ipNet.IP); ok {
					ones, _ := ipNet.Mask.Size()
					prefixes = append(prefixes, netip.PrefixFrom(addr.Unmap(), ones))
				}
			}
		}
	}
	// A reordered address list alone must not tear down healthy connections.
	slices.SortFunc(prefixes, func(a, b netip.Prefix) int {
		if c := a.Addr().Compare(b.Addr()); c != 0 {
			return c
		}
		return a.Bits() - b.Bits()
	})
	return &control.Interface{
		Index:     iface.Index,
		MTU:       iface.MTU,
		Name:      iface.Name,
		Addresses: prefixes,
		Flags:     iface.Flags,
	}
}

// detectPrimaryPhysicalInterface selects an active non-tunnel, non-AWDL
// physical interface for App-process temporary node/route probes.
func detectPrimaryPhysicalInterface() *control.Interface {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var fallback *control.Interface
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		excluded := false
		for _, prefix := range excludedPhysicalPrefixes {
			if strings.HasPrefix(iface.Name, prefix) {
				excluded = true
				break
			}
		}
		if excluded {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil || len(addrs) == 0 {
			continue
		}
		hasGlobal := false
		for _, a := range addrs {
			if ipNet, ok := a.(*net.IPNet); ok && !ipNet.IP.IsLoopback() && !ipNet.IP.IsLinkLocalUnicast() {
				hasGlobal = true
				break
			}
		}
		if !hasGlobal {
			continue
		}
		candidate := resolveControlInterface(iface.Name, iface.Index)
		if candidate == nil {
			continue
		}
		if strings.HasPrefix(iface.Name, "en") {
			return candidate
		}
		if fallback == nil {
			fallback = candidate
		}
	}
	return fallback
}

func exchangeGeoDirectories(a, b string) error {
	return unix.RenamexNp(a, b, unix.RENAME_SWAP)
}
