//go:build !darwin

// SPDX-License-Identifier: GPL-3.0-or-later

package smartswitch

import "syscall"

func bindControlForInterface(_, _ string) func(network, addr string, c syscall.RawConn) error {
	return nil
}
