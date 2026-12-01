// SPDX-License-Identifier: GPL-3.0-or-later

package geodata

import (
	"fmt"
	"net/netip"
	"slices"
	"strings"
)

// RenderGeoIPNFT renders an atomic nftables set-update script that flushes and
// repopulates the given IPv4 and IPv6 sets inside `table inet <tableName>`.
func RenderGeoIPNFT(tableName, setV4, setV6 string, cidrs []string) string {
	var v4, v6 []string
	for _, raw := range cidrs {
		prefix, err := netip.ParsePrefix(strings.TrimSpace(raw))
		if err != nil {
			continue
		}
		prefix = prefix.Masked()
		if prefix.Addr().Is4() {
			v4 = append(v4, prefix.String())
		} else {
			v6 = append(v6, prefix.String())
		}
	}
	slices.Sort(v4)
	v4 = slices.Compact(v4)
	slices.Sort(v6)
	v6 = slices.Compact(v6)

	const chunkSize = 500
	var b strings.Builder
	writeSet := func(setName string, items []string) {
		fmt.Fprintf(&b, "flush set inet %s %s\n", tableName, setName)
		for i := 0; i < len(items); i += chunkSize {
			end := min(i+chunkSize, len(items))
			fmt.Fprintf(&b, "add element inet %s %s { %s }\n", tableName, setName, strings.Join(items[i:end], ", "))
		}
	}
	writeSet(setV4, v4)
	writeSet(setV6, v6)
	return b.String()
}
