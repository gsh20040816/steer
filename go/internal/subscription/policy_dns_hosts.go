// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"encoding/json"
	"fmt"
	"strings"
)

// Submelo emits a leading ip_accept_any lookup against an inline hosts
// transport. Only lift exact records from a leading hosts rule. A later rule
// might be shadowed by a previous resolver, reject or complex matcher, and
// must never be promoted ahead of it. Paths are not part of the output model.
func policyDNSHosts(dns *singBoxDNSSection, skip func(string, string, string)) (map[string][]string, error) {
	if dns == nil || len(dns.Rules) == 0 {
		return nil, nil
	}
	servers := make(map[string]singBoxDNSServer)
	for _, server := range dns.Servers {
		if server.Type != "hosts" || server.Tag == "" || len(server.Predefined) == 0 {
			continue
		}
		if _, exists := servers[server.Tag]; exists {
			return nil, fmt.Errorf("duplicate policy DNS hosts tag")
		}
		servers[server.Tag] = server
	}
	for i, r := range dns.Rules {
		server, ok := servers[r.Server]
		if !ok {
			continue
		}
		if i != 0 || !unconditionalHostLookup(r) {
			skip("dns", "UNSUPPORTED_PARAMETER", "Skipped non-leading or conditional static DNS rule")
			continue
		}
		var records map[string]stringOrSlice
		if server.Path != "" || json.Unmarshal(server.Predefined, &records) != nil || records == nil {
			return nil, fmt.Errorf("policy DNS hosts require inline addresses only")
		}
		allowed := make(map[string]bool, len(r.Domain))
		for _, name := range r.Domain {
			allowed[canonicalHostName(name)] = true
		}
		hosts := make(map[string][]string)
		for name, values := range records {
			domain := canonicalHostName(name)
			if len(allowed) != 0 && !allowed[domain] {
				continue
			}
			if _, exists := hosts[domain]; exists {
				return nil, fmt.Errorf("duplicate canonical DNS host in policy")
			}
			// Canonical Intent validation checks each domain, address and size
			// limit before the updated subscription can be persisted.
			hosts[domain] = values
		}
		return hosts, nil
	}
	return nil, nil
}

func unconditionalHostLookup(r singBoxDNSRule) bool {
	return !r.Invert && !r.UnsupportedMatch && (r.Type == "" || r.Type == "default") &&
		(r.Action == "" || r.Action == "route") && (r.IPAcceptAny || len(r.Domain) > 0) &&
		len(r.Rules)+len(r.RuleSet)+len(r.DomainRegex)+len(r.DomainSuffix)+len(r.DomainKeyword) == 0
}

func canonicalHostName(name string) string {
	return strings.ToLower(strings.TrimSuffix(name, "."))
}
