// SPDX-License-Identifier: GPL-3.0-or-later
package openwrt

import "github.com/gsh20040816/steer/go/internal/nftables"

func RenderFirewall(plan Plan) string {
	return nftables.Render(nftables.Config{
		TunInterface:     plan.Resources.TunInterface,
		InputMark:        plan.Resources.AutoRedirectInputMark,
		OutputMark:       plan.Resources.AutoRedirectOutputMark,
		DNSPort:          plan.Resources.DNSPort,
		IncludeNTPBypass: true,
		UnderlayIPv4:     plan.Resources.UnderlayIPv4,
		UnderlayIPv6:     plan.Resources.UnderlayIPv6,
		Bypass:           plan.Resources.Bypass,
		DirectRules:      plan.Resources.DirectRules,
		GeoIPCNFile:      plan.Resources.GeoIPCNFile,
		WGAllowedV4:      plan.Resources.WGAllowedV4,
		WGAllowedV6:      plan.Resources.WGAllowedV6,
	})
}
