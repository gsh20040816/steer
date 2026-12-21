// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"bytes"
	"reflect"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestPolicyDNSHostsRefreshAndIsolation(t *testing.T) {
	cfg := basePolicyTestIntent("https://sub.example/full.json")
	cfg.Subscriptions = append(cfg.Subscriptions, model.Subscription{
		ID: "other", Enabled: true, Mode: "policy", URL: "https://other.example/full.json",
		DNSHosts: map[string][]string{"other.test": {"10.8.0.4"}},
	})
	const resolver = `{"domain_suffix": ["bovmelo.top"], "server": "dns-campus"}`
	const lookup = `{"ip_accept_any": true, "server": "dns-hosts"}`
	raw := strings.Replace(samplePolicyConfigJSON(), resolver, lookup, 1)
	raw = strings.Replace(raw, `"sub.bovmelo.top": "10.8.0.3"`, `"SUB.bovmelo.top.": "10.8.0.3", "extra.test": ["10.8.0.5","fd88::5"]`, 1)
	update := func(base model.Intent, body string, enabled bool) model.Intent {
		t.Helper()
		synced, err := applyPolicySubscription(base, base.Subscriptions[0], body, SubscriptionNodes(base, "submelo"),
			UpdateOptions{AllowWireGuard: true, AllowDNSHosts: enabled, AvailableGeo: map[string]bool{"geosite:cn": true}})
		if err != nil {
			t.Fatal(err)
		}
		if result := model.Validate(synced.Candidate); !result.OK {
			t.Fatalf("invalid candidate: %+v", result.Errors)
		}
		var buf bytes.Buffer
		if err := model.EncodeJSON(&buf, synced.Candidate); err != nil {
			t.Fatal(err)
		}
		saved, err := model.DecodeJSON(&buf)
		if err != nil {
			t.Fatal(err)
		}
		return saved
	}

	first := update(cfg, raw, true)
	want := map[string][]string{"sub.bovmelo.top": {"10.8.0.3"}, "extra.test": {"10.8.0.5", "fd88::5"}}
	if !reflect.DeepEqual(first.Subscriptions[0].DNSHosts, want) || cfg.Subscriptions[0].DNSHosts != nil {
		t.Fatal("expected normalized inline hosts without mutating original subscriptions")
	}
	second := update(first, strings.Replace(raw, lookup, `{"domain":"extra.test","server":"dns-hosts"}`, 1), true)
	if !reflect.DeepEqual(second.Subscriptions[0].DNSHosts, map[string][]string{"extra.test": {"10.8.0.5", "fd88::5"}}) {
		t.Fatal("exact matcher must replace old entries without broadening the new policy")
	}
	if len(first.Subscriptions[0].DNSHosts) != 2 || !reflect.DeepEqual(second.Subscriptions[1], cfg.Subscriptions[1]) {
		t.Fatal("refresh mutated an earlier configuration or an unrelated subscription")
	}
	for name, payload := range map[string]string{
		"shadowed":     samplePolicyConfigJSON(),
		"unreferenced": strings.ReplaceAll(raw, `"server": "dns-hosts"`, `"server": "dns-remote"`),
		"conditional":  strings.Replace(raw, lookup, `{"server":"dns-hosts","ip_accept_any":true,"network":"tcp"}`, 1),
		"inverted":     strings.Replace(raw, lookup, `{"server":"dns-hosts","invert":true,"ip_accept_any":true}`, 1),
	} {
		t.Run(name, func(t *testing.T) {
			if len(update(first, payload, true).Subscriptions[0].DNSHosts) != 0 {
				t.Fatal("inactive or conditional hosts must not override DNS")
			}
		})
	}
	if len(update(cfg, raw, false).Subscriptions[0].DNSHosts) != 0 {
		t.Fatal("other platform imported hosts without opting in")
	}
	first.Subscriptions[0].Mode = "nodes"
	pruned, changed := PruneOrphanPolicyObjects(first)
	if !changed || len(pruned.Subscriptions[0].DNSHosts) != 0 || !reflect.DeepEqual(pruned.Subscriptions[1], cfg.Subscriptions[1]) {
		t.Fatal("switching away from policy must prune only the affected hosts")
	}
}

func TestPolicyDNSHostsRejectFileAndAmbiguousRecords(t *testing.T) {
	cfg := basePolicyTestIntent("https://sub.example/full.json")
	for _, raw := range []string{
		`"path":"/etc/hosts","predefined":{"private.test":"10.8.0.3"}`,
		`"predefined":{"private.test":"10.8.0.3","PRIVATE.test.":"10.8.0.4"}`,
		`"predefined":{"private.test":{"path":"hosts"}}`,
	} {
		payload := `{"dns":{"servers":[{"type":"hosts","tag":"static",` + raw + `}],"rules":[{"server":"static","ip_accept_any":true}]},"outbounds":[{"type":"socks","tag":"proxy","server":"proxy.test","server_port":1080}]}`
		if _, err := applyPolicySubscription(cfg, cfg.Subscriptions[0], payload, nil, UpdateOptions{AllowDNSHosts: true}); err == nil || !strings.Contains(err.Error(), "DNS host") {
			t.Fatalf("expected static DNS error, got %v", err)
		}
	}
}
