// SPDX-License-Identifier: GPL-3.0-or-later
// Package sources centralizes non-secret data-service defaults.
package sources

import (
	_ "embed"
	"encoding/json"
	"strings"
)

//go:embed defaults.json
var defaults []byte

// GeoRules may be overridden at build time with -ldflags -X.
var GeoRules string

func init() {
	if GeoRules != "" {
		return
	}
	var cfg struct{ Geo string }
	if err := json.Unmarshal(defaults, &cfg); err != nil {
		panic(err)
	}
	GeoRules = cfg.Geo[:strings.LastIndex(cfg.Geo, "/")] + "/rules"
}
