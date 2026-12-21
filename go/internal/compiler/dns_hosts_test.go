// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"reflect"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestCompilePolicyDNSHosts(t *testing.T) {
	cfg := representativeIntent()
	cfg.Subscriptions = []model.Subscription{
		{ID: "first", Enabled: true, Mode: "policy", DNSHosts: map[string][]string{"one.test": {"10.8.0.3"}}},
		{ID: "second", Enabled: true, Mode: "policy", DNSHosts: map[string][]string{"two.test": {"fd88::4", "10.8.0.4"}}},
		{ID: "inactive", Enabled: false, Mode: "policy", DNSHosts: map[string][]string{"skip.test": {"10.8.0.5"}}},
	}
	cfg.Rules = []model.Rule{
		{ID: "manual", Enabled: true, Route: "block", DNSProfile: "public", DomainMatch: []string{"full:blocked.test"}},
		{ID: "policy_2", Enabled: true, Route: "direct", DNSProfile: "public", DomainMatch: []string{"domain:test"}, SourceSubscription: "second"},
		{ID: "default", Enabled: true, Default: true, Route: "direct", DNSProfile: "public"},
	}
	output := Compile(cfg, testOptions())
	dns := output.SingBox["dns"].(map[string]any)
	rules := dns["rules"].([]any)
	if len(rules) != 7 || rules[0].(map[string]any)["server"] != BootstrapDNSServerTag ||
		rules[1].(map[string]any)["action"] != "reject" || rules[6].(map[string]any)["action"] != "route" {
		t.Fatalf("bootstrap, manual or policy DNS order changed: %#v", rules)
	}
	for i, want := range []struct{ domain, family, rr string }{
		{"one.test", "A", "one.test. 60 IN A 10.8.0.3"},
		{"one.test", "AAAA", ""},
		{"two.test", "A", "two.test. 60 IN A 10.8.0.4"},
		{"two.test", "AAAA", "two.test. 60 IN AAAA fd88::4"},
	} {
		expect := map[string]any{"domain": []string{want.domain}, "query_type": []string{want.family}, "action": "predefined", "rcode": "NOERROR"}
		if want.rr != "" {
			expect["answer"] = []string{want.rr}
		}
		if !reflect.DeepEqual(rules[i+2], expect) {
			t.Fatalf("unexpected static DNS answer: %#v", rules[i+2])
		}
	}
	for _, server := range dns["servers"].([]any) {
		if server.(map[string]any)["type"] == "hosts" {
			t.Fatal("static records must not read the system hosts file")
		}
	}
	cfg.Subscriptions = nil
	plain := Compile(cfg, testOptions())
	if !reflect.DeepEqual(output.SingBox["route"], plain.SingBox["route"]) {
		t.Fatal("static DNS answers must not add traffic routes")
	}
}
