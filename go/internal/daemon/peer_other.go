// SPDX-License-Identifier: GPL-3.0-or-later
//go:build !linux && !darwin

package daemon

import (
	"errors"
	"net"
)

func authorizePeer(_ *net.UnixConn, _ int) error {
	return errors.New("peer credential verification is unsupported on this OS")
}
