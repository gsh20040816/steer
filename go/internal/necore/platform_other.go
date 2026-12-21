//go:build !darwin

// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"fmt"

	"github.com/sagernet/sing-box/option"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/control"
)

func detectPrimaryPhysicalInterface() *control.Interface { return nil }

type NEPlatformInterface struct {
	basePlatformStub
}

func NewNEPlatformInterface() *NEPlatformInterface {
	return &NEPlatformInterface{}
}

func (NEPlatformInterface) UpdateDefaultInterface(_ string, _ int) {}
func (NEPlatformInterface) UsePlatformInterface() bool             { return true }
func (NEPlatformInterface) OpenInterface(_ *tun.Options, _ option.TunPlatformOptions) (tun.Tun, error) {
	return nil, fmt.Errorf("NEPlatformInterface is only supported on darwin")
}

func exchangeGeoDirectories(a, b string) error {
	return fmt.Errorf("atomic Geo directory exchange requires macOS")
}
