// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"maps"
	"net/netip"
	"slices"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

// Index by position in intent.Rules so exact DNS answers do not change traffic
// routing, manual DNS precedence or the order of multiple policy subscriptions.
func policyDNSHostRules(intent model.Intent) map[int][]any {
	first := make(map[string]int)
	for i, rule := range intent.Rules {
		if rule.Enabled && !rule.Default && rule.SourceSubscription != "" {
			if _, found := first[rule.SourceSubscription]; !found {
				first[rule.SourceSubscription] = i
			}
		}
	}
	byIndex := make(map[int][]any)
	at := len(intent.Rules)
	for _, sub := range slices.Backward(intent.Subscriptions) {
		if pos, found := first[sub.ID]; found {
			at = pos
		}
		if sub.Enabled && sub.Mode == "policy" && len(sub.DNSHosts) != 0 {
			byIndex[at] = append(staticDNSRules(sub.DNSHosts), byIndex[at]...)
		}
	}
	return byIndex
}

// sing-box's hosts transport consults a system file when path is unset.
// Generate only predefined A/AAAA answers instead. Return NODATA for a
// missing family rather than resolving the internal name via public DNS.
func staticDNSRules(hosts map[string][]string) []any {
	rules := make([]any, 0, len(hosts)*2)
	for _, name := range slices.Sorted(maps.Keys(hosts)) {
		for _, family := range []string{"A", "AAAA"} {
			rule := map[string]any{
				"domain": []string{name}, "query_type": []string{family},
				"action": "predefined", "rcode": "NOERROR",
			}
			var answers []string
			for _, raw := range hosts[name] {
				if addr, err := netip.ParseAddr(raw); err == nil && addr.Is4() == (family == "A") {
					answers = append(answers, name+". 60 IN "+family+" "+addr.String())
				}
			}
			if len(answers) > 0 {
				rule["answer"] = answers
			}
			rules = append(rules, rule)
		}
	}
	return rules
}
