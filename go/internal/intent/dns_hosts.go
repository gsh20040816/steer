// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import (
	"net/netip"
	"strings"
)

// Static policy records only map exact names to private, unscoped addresses.
// Never import wildcards, loopback, link-local or file-backed host lookups.
func validateDNSHosts(sub Subscription, issue issueFn) {
	if len(sub.DNSHosts) == 0 {
		return
	}
	invalid := func(message string) {
		issue("INVALID_DNS_HOSTS", "subscription", sub.ID, "dns_hosts", message)
	}
	if sub.Mode != "policy" || len(sub.DNSHosts) > 1024 {
		invalid("static DNS requires a policy subscription with at most 1024 hosts")
		return
	}
	for domain, values := range sub.DNSHosts {
		_, literalErr := netip.ParseAddr(domain)
		if !validDomain(domain) || domain != strings.ToLower(domain) || literalErr == nil ||
			domain == "localhost" || strings.HasSuffix(domain, ".localhost") ||
			len(values) == 0 || len(values) > 32 {
			invalid("static DNS requires exact lowercase host names and 1 to 32 addresses each")
			return
		}
		for _, raw := range values {
			ip, err := netip.ParseAddr(raw)
			if err != nil || !ip.IsPrivate() || ip.Is4In6() || ip.Zone() != "" {
				invalid("static DNS addresses must be private IPv4 or IPv6 literals")
				return
			}
		}
	}
}
