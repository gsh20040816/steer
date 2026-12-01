// SPDX-License-Identifier: GPL-3.0-or-later
//go:build linux

package daemon

import (
	"fmt"
	"net"
	"os"
	"os/user"
	"strconv"

	"golang.org/x/sys/unix"
)

func authorizePeer(conn *net.UnixConn, allowedGID int) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return fmt.Errorf("inspect peer credentials: %w", err)
	}
	var cred *unix.Ucred
	var ctlErr error
	if err := raw.Control(func(fd uintptr) {
		cred, ctlErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return fmt.Errorf("read peer credentials: %w", err)
	}
	if ctlErr != nil {
		return fmt.Errorf("getsockopt SO_PEERCRED: %w", ctlErr)
	}
	if cred.Uid == 0 || int(cred.Uid) == os.Geteuid() {
		return nil
	}
	if allowedGID >= 0 && (int(cred.Gid) == allowedGID || uidInGroup(cred.Uid, allowedGID)) {
		return nil
	}
	return fmt.Errorf("peer uid %d is not authorized", cred.Uid)
}

func uidInGroup(uid uint32, targetGID int) bool {
	u, err := user.LookupId(strconv.FormatUint(uint64(uid), 10))
	if err != nil {
		return false
	}
	gids, err := u.GroupIds()
	if err != nil {
		return false
	}
	target := strconv.Itoa(targetGID)
	for _, g := range gids {
		if g == target {
			return true
		}
	}
	return false
}
