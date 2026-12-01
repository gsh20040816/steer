// SPDX-License-Identifier: GPL-3.0-or-later
//go:build darwin

package daemon

import (
	"fmt"
	"net"
	"os"

	"golang.org/x/sys/unix"
)

func authorizePeer(conn *net.UnixConn, allowedGID int) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return fmt.Errorf("inspect peer credentials: %w", err)
	}
	var cred *unix.Xucred
	var ctlErr error
	if err := raw.Control(func(fd uintptr) {
		cred, ctlErr = unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	}); err != nil {
		return fmt.Errorf("read peer credentials: %w", err)
	}
	if ctlErr != nil {
		return fmt.Errorf("getsockopt LOCAL_PEERCRED: %w", ctlErr)
	}
	if cred.Uid == 0 || int(cred.Uid) == os.Geteuid() {
		return nil
	}
	if allowedGID >= 0 {
		count := int(cred.Ngroups)
		if count > len(cred.Groups) {
			count = len(cred.Groups)
		}
		for i := 0; i < count; i++ {
			if int(cred.Groups[i]) == allowedGID {
				return nil
			}
		}
	}
	return fmt.Errorf("peer uid %d is not authorized", cred.Uid)
}
