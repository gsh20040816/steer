// SPDX-License-Identifier: GPL-3.0-or-later

package geodata

import (
	"strings"
	"testing"
)

func TestRenderGeoIPNFT(t *testing.T) {
	out := RenderGeoIPNFT("steer", "geoip_cn_v4", "geoip_cn_v6", []string{
		"223.5.5.0/24", "114.114.114.0/24", "223.5.5.0/24",
		"2400:3200::/32", "2001:da8::/32", "invalid",
	})
	want := strings.Join([]string{
		"flush set inet steer geoip_cn_v4",
		"add element inet steer geoip_cn_v4 { 114.114.114.0/24, 223.5.5.0/24 }",
		"flush set inet steer geoip_cn_v6",
		"add element inet steer geoip_cn_v6 { 2001:da8::/32, 2400:3200::/32 }",
		"",
	}, "\n")
	if out != want {
		t.Fatalf("unexpected nft output:\ngot:\n%s\nwant:\n%s", out, want)
	}
}
