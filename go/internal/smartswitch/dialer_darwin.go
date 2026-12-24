//go:build darwin

// SPDX-License-Identifier: GPL-3.0-or-later

package smartswitch

import (
	"net"
	"net/netip"
	"syscall"

	"golang.org/x/sys/unix"
)

func bindControlForInterface(ifaceName, address string) func(network, addr string, c syscall.RawConn) error {
	host, _, err := net.SplitHostPort(address)
	if err == nil {
		if ip, parseErr := netip.ParseAddr(host); parseErr == nil && ip.Unmap().IsLoopback() {
			return nil
		}
	}
	name := ifaceName
	if name == "" {
		name = ReadInterfaceWANInfo("").Interface
	}
	if name == "" {
		return nil
	}
	iface, err := net.InterfaceByName(name)
	if err != nil || iface == nil || iface.Index <= 0 {
		return nil
	}
	idx := iface.Index
	return func(network, _ string, c syscall.RawConn) error {
		var sockErr error
		if ctrlErr := c.Control(func(fd uintptr) {
			switch network {
			case "tcp4", "udp4":
				sockErr = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, idx)
			case "tcp6", "udp6":
				sockErr = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, idx)
			default:
				sockErr = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, idx)
			}
		}); ctrlErr != nil {
			return ctrlErr
		}
		return sockErr
	}
}
