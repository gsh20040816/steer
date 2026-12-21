// SPDX-License-Identifier: GPL-3.0-or-later

package compiler

import (
	"reflect"
	"strings"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

func TestDNSGroupIndependentEgressAndPinnedNode(t *testing.T) {
	v := representativeIntent()
	another := v.Nodes[0]
	another.ID = "second"
	another.Server = "other.example"
	v.Nodes = append(v.Nodes, another)
	v.Routes[1].Nodes = []string{"node", "second"}
	v.Routes[1].Node = ""
	v.DNSProfiles[0].QueryRoute = "proxy"
	before := Compile(v, testOptions()).SingBox
	v.Main.DNSGroups = []model.DNSGroup{{Profile: "public", Route: "direct", Members: []string{"public"}, Strategy: "manual", Exit: "proxy", Node: "second", Cache: "off"}}
	after := Compile(v, testOptions()).SingBox
	if !reflect.DeepEqual(before["outbounds"], after["outbounds"]) {
		t.Fatal("changed business outbounds")
	}
	original, pinned := false, false
	for _, item := range after["dns"].(map[string]any)["servers"].([]any) {
		server := item.(map[string]any)
		tag := server["tag"].(string)
		if tag == dnsPathTag("public", "proxy") && server["detour"] == routeTag("proxy") {
			original = true
		}
		if strings.HasPrefix(tag, dnsPathTag("public", "direct")+"-pool-") && server["detour"] == routeMemberTag("proxy", "second") {
			pinned = true
		}
	}
	if !original || !pinned {
		t.Fatalf("original=%v pinned=%v", original, pinned)
	}
}
