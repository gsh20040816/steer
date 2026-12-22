// SPDX-License-Identifier: GPL-3.0-or-later

package linux

import (
	"github.com/steer-org/steer/go/internal/geodata"
	model "github.com/steer-org/steer/go/internal/intent"
	platformvalidation "github.com/steer-org/steer/go/internal/validation"
)

func Validate(value model.Intent) model.Validation {
	return ValidateWithGeoDataDirectory(value, geodata.DefaultSeedDirectory)
}

func ValidateWithGeoDataDirectory(value model.Intent, seedDirectory string) model.Validation {
	return platformvalidation.Validate(value, platformvalidation.Options{
		ReservedListeners: []model.Listener{
			platformvalidation.ReservedListener("0.0.0.0", DNSPort, "Linux DNS IPv4"),
			platformvalidation.ReservedListener("::", DNSPort6, "Linux DNS IPv6"),
		},
		IPv6WildcardDualStack: true,
		GeoDataDirectory:      seedDirectory,
	})
}
