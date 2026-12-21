// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import "testing"

func TestValidatePolicyDNSHosts(t *testing.T) {
	for _, tt := range []struct {
		name, domain, mode string
		ips                []string
		ok                 bool
	}{
		{"private", "lan.test", "policy", []string{"10.8.0.3", "fd88::1"}, true},
		{"wildcard", "*.test", "policy", []string{"10.8.0.3"}, false},
		{"literal", "10.8.0.4", "policy", []string{"10.8.0.3"}, false},
		{"newline", "lan.test\n", "policy", []string{"10.8.0.3"}, false},
		{"empty", "lan.test", "policy", nil, false},
		{"scoped", "lan.test", "policy", []string{"fd88::3%en0"}, false},
		{"loopback", "lan.test", "policy", []string{"127.0.0.1"}, false},
		{"link-local", "lan.test", "policy", []string{"169.254.169.254"}, false},
		{"non-literal", "lan.test", "policy", []string{"another.test"}, false},
		{"nodes", "lan.test", "nodes", []string{"10.8.0.3"}, false},
	} {
		t.Run(tt.name, func(t *testing.T) {
			cfg := validIntent()
			cfg.Subscriptions = []Subscription{{ID: "test", Enabled: true, Mode: tt.mode, URL: "https://sub.test/", DNSHosts: map[string][]string{tt.domain: tt.ips}}}
			if got := Validate(cfg); got.OK != tt.ok || !got.OK && got.Errors[0].Code != "INVALID_DNS_HOSTS" {
				t.Fatalf("unexpected validation: %+v", got.Errors)
			}
		})
	}
}
