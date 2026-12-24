// SPDX-License-Identifier: GPL-3.0-or-later

package intent

import (
	"encoding/json"
	"strings"
	"testing"
)

func selectorAutoTestIntent() Intent {
	return Intent{
		Main: Main{
			ID: "main", SchemaVersion: SchemaVersion, Enabled: true, LogLevel: "warn",
			ProbeDirectURL: "https://direct.example/", ProbeProxyURL: "https://proxy.example/", SpeedtestProxyURL: "https://speed.example/",
		},
		Bootstrap: Bootstrap{ID: "bootstrap", Protocol: "udp", Server: "1.1.1.1", ServerPort: 53, Strategy: "prefer_ipv4"},
		Nodes:     []Node{{ID: "n1", Enabled: true, Type: "socks", Server: "198.51.100.1", ServerPort: 1080}},
		Routes: []Route{
			{ID: "direct", Enabled: true, Kind: "direct"},
			{ID: "proxy", Enabled: true, Kind: "single", Node: "n1"},
			{ID: "home", Enabled: true, Name: "家庭内网", Kind: "selector", Members: []string{"direct", "proxy"}},
		},
		DNSProfiles: []DNSProfile{{ID: "public", Enabled: true, Protocol: "udp", Server: "1.1.1.1", ServerPort: 53}},
		Rules:       []Rule{{ID: "default", Enabled: true, Default: true, DNSProfile: "public", Route: "home"}},
	}
}

func TestSelectorAutosValidationAndJSONOmit(t *testing.T) {
	v := selectorAutoTestIntent()
	raw, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "selector_autos") {
		t.Fatalf("expected empty selector_autos to be omitted: %s", raw)
	}

	rulesAuto := SelectorAuto{
		Route:           "home",
		Mode:            "rules",
		DefaultAuto:     true,
		Fallback:        "proxy",
		IntervalSeconds: 30,
		FailThreshold:   2,
		Rules: []SelectorAutoRule{
			{
				Name:   "家庭路由器",
				Target: "direct",
				Probes: []SelectorAutoProbe{
					{Kind: "dns", Server: "192.168.1.1", Domain: "router.home.arpa", ExpectIPs: []string{"192.168.1.100"}},
					{Kind: "dns", Server: "192.168.1.1", Domain: "probe.home.arpa", QType: "TXT", ExpectText: []string{"home-token"}},
					{Kind: "tcp", Server: "192.168.1.1", Port: 22, TimeoutMS: 800},
					{Kind: "http", URL: "https://192.168.1.1/", ExpectStatus: []int{200, 302}, TLSSHA256: strings.Repeat("ab", 32), Insecure: true},
					{Kind: "subnet", CIDRs: []string{"192.168.1.0/24"}},
				},
			},
		},
	}
	v.Main.SelectorAutos = []SelectorAuto{rulesAuto}
	if got := Validate(v); !got.OK || len(got.Warnings) != 0 {
		t.Fatalf("expected valid rules selector_auto with no warnings, got errors=%+v warnings=%+v", got.Errors, got.Warnings)
	}

	// Insecure HTTPS probe without tls_sha256 must emit a warning.
	warnIntent := selectorAutoTestIntent()
	warnIntent.Main.SelectorAutos = []SelectorAuto{{
		Route:    "home",
		Mode:     "rules",
		Fallback: "proxy",
		Rules: []SelectorAutoRule{{
			Target: "direct",
			Probes: []SelectorAutoProbe{{Kind: "http", URL: "https://192.168.1.1/", Insecure: true}},
		}},
	}}
	warnRes := Validate(warnIntent)
	if !warnRes.OK || len(warnRes.Warnings) == 0 || warnRes.Warnings[0].Code != "INSECURE_SELECTOR_AUTO_PROBE" {
		t.Fatalf("expected INSECURE_SELECTOR_AUTO_PROBE warning, got %+v", warnRes)
	}

	scriptAuto := SelectorAuto{
		Route:    "home",
		Mode:     "script",
		Fallback: "proxy",
		Script: `def select(ctx):
    if ctx.dns("192.168.1.1:53", "probe.home.arpa", qtype="TXT").ok:
        return "direct"
    return "proxy"
`,
	}
	v.Main.SelectorAutos = []SelectorAuto{scriptAuto}
	if got := Validate(v); !got.OK {
		t.Fatalf("expected valid script selector_auto, got errors: %+v", got.Errors)
	}

	cases := []struct {
		name string
		item SelectorAuto
	}{
		{"missing-route", SelectorAuto{Mode: "rules", Fallback: "proxy", Rules: rulesAuto.Rules}},
		{"non-selector-route", SelectorAuto{Route: "proxy", Mode: "rules", Fallback: "direct", Rules: rulesAuto.Rules}},
		{"bad-fallback", SelectorAuto{Route: "home", Mode: "rules", Fallback: "missing", Rules: rulesAuto.Rules}},
		{"bad-mode", SelectorAuto{Route: "home", Mode: "auto", Fallback: "proxy", Rules: rulesAuto.Rules}},
		{"rules-empty", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy"}},
		{"rules-with-script", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: rulesAuto.Rules, Script: scriptAuto.Script}},
		{"script-with-rules", SelectorAuto{Route: "home", Mode: "script", Fallback: "proxy", Rules: rulesAuto.Rules, Script: scriptAuto.Script}},
		{"script-empty", SelectorAuto{Route: "home", Mode: "script", Fallback: "proxy", Script: "   "}},
		{"interval-too-small", SelectorAuto{Route: "home", Mode: "script", Fallback: "proxy", Script: scriptAuto.Script, IntervalSeconds: 2}},
		{"threshold-too-large", SelectorAuto{Route: "home", Mode: "script", Fallback: "proxy", Script: scriptAuto.Script, FailThreshold: 20}},
		{"dns-domain-server", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "dns", Server: "dns.example", Domain: "a.example"}}}}}},
		{"dns-loopback-server", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "dns", Server: "127.0.0.1", Domain: "a.example"}}}}}},
		{"dns-txt-with-expect-ips", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "dns", Server: "192.168.1.1", Domain: "a.example", QType: "TXT", ExpectIPs: []string{"192.168.1.1"}}}}}}},
		{"dns-a-with-expect-text", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "dns", Server: "192.168.1.1", Domain: "a.example", QType: "A", ExpectText: []string{"tok"}}}}}}},
		{"dns-cross-field", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "dns", Server: "192.168.1.1", Domain: "a.example", URL: "http://192.168.1.1"}}}}}},
		{"tcp-missing-port", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "tcp", Server: "192.168.1.1"}}}}}},
		{"tcp-loopback", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "tcp", Server: "127.0.0.1", Port: 22}}}}}},
		{"http-hostname-rejected", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "http", URL: "https://router.home.arpa/"}}}}}},
		{"http-loopback-rejected", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "http", URL: "http://127.0.0.1:8080/"}}}}}},
		{"http-bad-tls-fp", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "http", URL: "https://192.168.1.1/", TLSSHA256: "xyz"}}}}}},
		{"http-insecure-on-http", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "http", URL: "http://192.168.1.1/", Insecure: true}}}}}},
		{"subnet-bad-cidr", SelectorAuto{Route: "home", Mode: "rules", Fallback: "proxy", Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"192.168.1.1"}}}}}}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			testIntent := selectorAutoTestIntent()
			testIntent.Main.SelectorAutos = []SelectorAuto{tc.item}
			if got := Validate(testIntent); got.OK {
				t.Fatalf("case %s unexpectedly validated OK", tc.name)
			}
		})
	}

	// Route ID colliding with <selector>-smart must be rejected.
	collide := selectorAutoTestIntent()
	collide.Routes = append(collide.Routes, Route{ID: "home-smart", Enabled: true, Kind: "single", Node: "n1"})
	collide.Main.SelectorAutos = []SelectorAuto{scriptAuto}
	if got := Validate(collide); got.OK {
		t.Fatal("expected collision with route ID home-smart to fail")
	}

	dup := selectorAutoTestIntent()
	dup.Main.SelectorAutos = []SelectorAuto{scriptAuto, scriptAuto}
	if got := Validate(dup); got.OK {
		t.Fatal("duplicate selector_auto route should fail")
	}

	// Multi-node single route (primary + UDP pool) with @auto fallback validates OK.
	pool := selectorAutoTestIntent()
	pool.Nodes = append(pool.Nodes, Node{ID: "n2", Enabled: true, Type: "socks", Server: "198.51.100.2", ServerPort: 1080})
	pool.Routes = []Route{
		{ID: "direct", Enabled: true, Kind: "direct"},
		{ID: "proxy", Enabled: true, Kind: "single", Nodes: []string{"n1", "n2"}, UDPNodes: []string{"n1", "n2"}},
	}
	pool.Rules[0].Route = "proxy"
	pool.Main.SelectorAutos = []SelectorAuto{
		{
			Route:       "proxy",
			Mode:        "script",
			DefaultAuto: true,
			Fallback:    SelectorAutoURLTestTarget,
			Script:      "def select(ctx):\n  return \"n1\" if ctx.in_subnet(\"10.0.0.0/8\") else \"@auto\"\n",
		},
		{
			Route:    "proxy",
			UDP:      true,
			Mode:     "rules",
			Fallback: SelectorAutoURLTestTarget,
			Rules: []SelectorAutoRule{{
				Name:   "Campus TCP-only",
				Target: "n2",
				Probes: []SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"10.0.0.0/8"}}},
			}},
		},
	}
	if got := Validate(pool); !got.OK {
		t.Fatalf("multi-node single pool smart switch should validate OK, got %+v", got.Errors)
	}

	// Multiple named smart-switch policies on the same exit group validate OK
	// when IDs are distinct and at most one sets default_auto=true.
	multi := selectorAutoTestIntent()
	multi.Main.SelectorAutos = []SelectorAuto{
		{
			ID: "campus_dns", Name: "校园 DNS", Route: "home", Mode: "rules", DefaultAuto: true, Fallback: "proxy",
			Rules: []SelectorAutoRule{{Target: "direct", Probes: []SelectorAutoProbe{{Kind: "dns", Server: "10.0.0.53", Domain: "intranet.campus.example"}}}},
		},
		{
			ID: "home_lan", Name: "家庭网络", Route: "home", Mode: "script", DefaultAuto: false, Fallback: "proxy",
			Script: "def select(ctx):\n  return \"direct\"\n",
		},
	}
	if got := Validate(multi); !got.OK {
		t.Fatalf("multiple named policies on one exit group should validate OK, got %+v", got.Errors)
	}
	// Two default_auto=true on the same group must be rejected.
	multi.Main.SelectorAutos[1].DefaultAuto = true
	if got := Validate(multi); got.OK {
		t.Fatal("two default_auto=true policies on the same exit group should fail")
	}
}

func TestPruneSelectorAutos(t *testing.T) {
	v := selectorAutoTestIntent()
	v.Routes = append(v.Routes, Route{ID: "backup", Enabled: true, Kind: "single", Node: "n1"})
	v.Routes[2].Members = []string{"direct", "proxy", "backup"}
	v.Main.SelectorAutos = []SelectorAuto{{
		Route:    "home",
		Mode:     "rules",
		Fallback: "backup",
		Rules: []SelectorAutoRule{
			{Name: "Direct", Target: "direct", Probes: []SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"192.168.1.0/24"}}}},
			{Name: "Removed", Target: "backup", Probes: []SelectorAutoProbe{{Kind: "subnet", CIDRs: []string{"10.0.0.0/24"}}}},
		},
	}}

	// Remove "backup" from routes and selector members.
	v.Routes = v.Routes[:3]
	v.Routes[2].Members = []string{"direct", "proxy"}
	if !PruneSelectorAutos(&v) {
		t.Fatal("expected PruneSelectorAutos to report change")
	}
	if len(v.Main.SelectorAutos) != 1 || len(v.Main.SelectorAutos[0].Rules) != 1 || v.Main.SelectorAutos[0].Fallback != "proxy" {
		t.Fatalf("unexpected pruned selector_autos: %+v", v.Main.SelectorAutos)
	}
	if got := Validate(v); !got.OK {
		t.Fatalf("pruned intent should validate OK, got %+v", got.Errors)
	}

	// Removing the selector route itself drops the entire entry.
	v.Routes = v.Routes[:2]
	v.Rules[0].Route = "direct"
	if !PruneSelectorAutos(&v) || len(v.Main.SelectorAutos) != 0 {
		t.Fatalf("expected selector_auto to be removed when selector route disappears: %+v", v.Main.SelectorAutos)
	}
	if got := Validate(v); !got.OK {
		t.Fatalf("intent after removing selector should validate OK, got %+v", got.Errors)
	}

	// Multi-node single route pruning: dropping fallback node resets fallback to @auto;
	// shrinking below 2 nodes removes the entry.
	pool := selectorAutoTestIntent()
	pool.Nodes = append(pool.Nodes,
		Node{ID: "n2", Enabled: true, Type: "socks", Server: "198.51.100.2", ServerPort: 1080},
		Node{ID: "n3", Enabled: true, Type: "socks", Server: "198.51.100.3", ServerPort: 1080},
	)
	pool.Routes[1] = Route{ID: "proxy", Enabled: true, Kind: "single", Nodes: []string{"n1", "n2"}}
	pool.Main.SelectorAutos = []SelectorAuto{{
		Route:    "proxy",
		Mode:     "script",
		Fallback: "n3",
		Script:   "def select(ctx):\n  return \"n1\"\n",
	}}
	if !PruneSelectorAutos(&pool) || len(pool.Main.SelectorAutos) != 1 || pool.Main.SelectorAutos[0].Fallback != SelectorAutoURLTestTarget {
		t.Fatalf("expected missing node fallback to reset to @auto: %+v", pool.Main.SelectorAutos)
	}
	pool.Routes[1].Nodes = []string{"n1"}
	if !PruneSelectorAutos(&pool) || len(pool.Main.SelectorAutos) != 0 {
		t.Fatalf("expected single-node route to prune smart switch: %+v", pool.Main.SelectorAutos)
	}
}
