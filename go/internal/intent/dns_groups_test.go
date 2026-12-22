// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestLocalDNSGroupValidation(t *testing.T) {
	v := validIntent()
	raw, _ := json.Marshal(v)
	if strings.Contains(string(raw), "dns_groups") {
		t.Fatal("legacy document changed")
	}
	g := DNSGroup{Profile: "dns", Route: "direct", Strategy: "manual", Members: []string{"dns"}, Exit: "proxy_route", Node: "proxy", Cache: "fresh", TTL: 3600, TimeoutMS: 100}
	v.Main.DNSGroups = []DNSGroup{g}
	if result := Validate(v); !result.OK {
		t.Fatal(result.Errors)
	}
	for _, change := range []func(*DNSGroup){
		func(x *DNSGroup) { x.Route = "old" },
		func(x *DNSGroup) { x.Profile = "old" },
		func(x *DNSGroup) { x.Strategy = "race" },
		func(x *DNSGroup) { x.Strategy = "fallback" },
		func(x *DNSGroup) { x.Exit = "block" },
		func(x *DNSGroup) { x.Node = "gone" },
		func(x *DNSGroup) { x.Exit = "" },
		func(x *DNSGroup) { x.Members = []string{"dns", "dns"} },
		func(x *DNSGroup) { x.Members = []string{"old"} },
		func(x *DNSGroup) { x.Cache = "auto" },
		func(x *DNSGroup) { x.TTL = 86401 },
		func(x *DNSGroup) { x.TimeoutMS = 99 },
		func(x *DNSGroup) { x.Family = "unknown" },
	} {
		x := g
		change(&x)
		v.Main.DNSGroups = []DNSGroup{x}
		if Validate(v).OK {
			t.Errorf("invalid group accepted %+v", x)
		}
	}
	v.Main.DNSGroups = []DNSGroup{g, g}
	if Validate(v).OK {
		t.Fatal("duplicate group accepted")
	}
}

func TestDNSProfileQueryRouteValidationAndBusinessDefault(t *testing.T) {
	v := validIntent()
	if got := v.DNSQueryRoute("dns", "proxy_route", false); got != "direct" {
		t.Fatalf("default direct route changed: %q", got)
	}
	if got := v.DNSQueryRoute("dns", "proxy_route", true); got != "proxy_route" {
		t.Fatalf("empty query_route did not follow business route, got %q", got)
	}
	v.DNSProfiles[0].QueryRoute = "proxy_route"
	if got := v.DNSQueryRoute("dns", "direct", true); got != "proxy_route" || !Validate(v).OK {
		t.Fatalf("explicit profile query route failed: route=%q validation=%#v", got, Validate(v).Errors)
	}
	v.Main.DNSGroups = []DNSGroup{{Profile: "dns", Route: "direct", Members: []string{"dns"}, Strategy: "manual"}}
	if got := v.DNSQueryRoute("dns", "direct", true); got != "direct" {
		t.Fatalf("explicit follow-business group returned %q", got)
	}
	v.Main.DNSGroups = nil
	v.DNSProfiles[0].QueryRoute = "missing"
	if Validate(v).OK {
		t.Fatal("missing DNS query route was accepted")
	}
}
