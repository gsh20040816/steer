// SPDX-License-Identifier: GPL-3.0-or-later

package openwrt

import "github.com/steer-org/steer/go/internal/geodata"

func GeoCatalog(seedDirectory, kind string) ([]string, error) {
	return geodata.Catalog(seedDirectory, kind)
}
