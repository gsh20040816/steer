// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"testing"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/sagernet/sing-box/protocol/group"
)

const nextExitDocument = `[
 {"id":{"subscription":"s","route":"mix","udp":false},"target":"steer-route-w","kind":"wireguard","source":"child"},
 {"id":{"route":"p","udp":false},"target":"steer-route-p-auto","kind":"auto"},
 {"id":{"route":"p","udp":true},"target":"steer-route-p-udp-node-n-node-1","kind":"node","source":"provider"}
]`

func TestNextExitMatchGeneration(t *testing.T) {
	var pending nextExits
	if err := json.Unmarshal([]byte(nextExitDocument), &pending); err != nil {
		t.Fatal(err)
	}
	v := model.Intent{
		Routes: []model.Route{
			{ID: "mix", Enabled: true, SourceSubscription: "s", Kind: "selector", Members: []string{"d", "w", "p"}},
			{ID: "w", Enabled: true, SourceSubscription: "child", Kind: "wireguard"},
			{ID: "p", Enabled: true, Kind: "single", Nodes: []string{"n-node-1", "n2"}, UDPNodes: []string{"n2", "n-node-1"}},
		},
		Nodes: []model.Node{{ID: "n-node-1", Enabled: true, NodeSource: model.NodeSource{SourceSubscription: "provider"}}},
	}
	expected := map[string]string{"steer-route-mix": "steer-route-w", "steer-route-p": "steer-route-p-auto", "steer-route-p-udp": "steer-route-p-udp-node-n-node-1"}
	if got := pending.resolve(v); !maps.Equal(got, expected) {
		t.Fatal(got)
	}
	v.Routes[0].SourceSubscription = "other"
	v.Nodes[0].SourceSubscription = "replacement"
	v.Routes[2].Nodes = []string{"n2"}
	if got := pending.resolve(v); len(got) != 0 {
		t.Fatal(got)
	}
	v.Routes[0].SourceSubscription = "s"
	v.Routes[1].SourceSubscription = "other"
	if got := pending.resolve(v); len(got) != 0 {
		t.Fatal(got)
	}
	v.Routes[1].SourceSubscription = "child"
	v.Routes[0].Members = []string{"d", "p"}
	if got := pending.resolve(v); len(got) != 0 {
		t.Fatal(got)
	}
}

func TestNextExitConsumedOnlyAfterSuccess(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "next-exits-v1.json")
	if err := os.WriteFile(path, []byte(nextExitDocument), 0600); err != nil {
		t.Fatal(err)
	}
	failure := errors.New("fixture failure")
	for _, err := range []error{failure, nil} {
		got := withNextExits(dir, nil, func(p nextExits) error {
			if len(p) != 3 {
				t.Fatal(p)
			}
			return err
		})
		if got != err {
			t.Fatal(got)
		}
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("request was not consumed")
	}
	if err := withNextExits(dir, nil, func(p nextExits) error {
		if len(p) != 0 {
			t.Fatal("replayed consumed selection")
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}

// Exercise a real sing-box cache and real selectors, with no VPN, inbound,
// DNS queries, WG endpoint, external controller or outbound traffic.
func TestNextExitOverridesCacheAtStart(t *testing.T) {
	dir := t.TempDir()
	raw := []byte(`{"log":{"disabled":true},"experimental":{"cache_file":{"enabled":true,"path":"cache.db","cache_id":"steer"}},
      "outbounds":[{"type":"direct","tag":"a"},{"type":"direct","tag":"b"},{"type":"direct","tag":"c"},
        {"type":"selector","tag":"mix","outbounds":["a","b","c"]},
        {"type":"selector","tag":"other","outbounds":["a","b"]}]}`)
	start := func(selections map[string]string) (*boxEngine, *group.Selector, *group.Selector) {
		t.Helper()
		engine, err := startSingBoxWithExits(raw, dir, nil, nil, selections)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(engine.Close)
		first, _ := engine.box.Outbound().Outbound("mix")
		second, _ := engine.box.Outbound().Outbound("other")
		return engine, first.(*group.Selector), second.(*group.Selector)
	}
	engine, first, second := start(nil)
	if !first.SelectOutbound("b") || !second.SelectOutbound("b") {
		t.Fatal("could not seed cache")
	}
	engine.Close()
	engine, first, _ = start(map[string]string{"mix": "a"})
	if first.Selected("tcp").Tag() != "a" {
		t.Fatal("explicit default must override cache")
	}
	engine.Close() // simulate failure publishing the generation
	engine, first, _ = start(nil)
	if first.Selected("tcp").Tag() != "b" {
		t.Fatal("failed activation changed existing cache")
	}
	engine.Close()
	engine, first, second = start(map[string]string{"mix": "c", "other": "gone"})
	engine.confirmExits(nil)
	if first.Selected("tcp").Tag() != "c" || first.Selected("udp").Tag() != "c" || second.Selected("tcp").Tag() != "b" {
		t.Fatal("startup choice lost or unrelated selector changed")
	}
	engine.Close()
	engine, first, _ = start(nil)
	if first.Selected("tcp").Tag() != "c" {
		t.Fatal("reload lost choice")
	}
	if !first.SelectOutbound("b") {
		t.Fatal("live switch rejected")
	}
	engine.Close()
	engine, first, _ = start(nil)
	if first.Selected("tcp").Tag() != "b" {
		t.Fatal("startup overrode later live choice")
	}
	engine.Close()
	_, first, _ = start(map[string]string{"mix": "a"})
	if first.Selected("tcp").Tag() != "a" {
		t.Fatal("explicit default must also beat stale cache")
	}
}
