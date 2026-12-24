// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/service"
	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
)

// The app writes this small sidecar while disconnected. No selection is
// embedded in the intent, generation digest or subscription.
type nextExit struct {
	ID struct {
		Subscription string `json:"subscription"`
		Route        string `json:"route"`
		UDP          bool   `json:"udp"`
	} `json:"id"`
	Target string `json:"target"`
	Kind   string `json:"kind"`
	Source string `json:"source"`
}

type nextExits []nextExit

// Called only by Start, under operation.lock (also held by the app on edit).
// Keep the request on failure, including failures publishing a generation.
func withNextExits(stateDir string, logs *logBuffer, activate func(nextExits) error) error {
	path := filepath.Join(stateDir, "next-exits-v1.json")
	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return activate(nil)
	}
	if err != nil {
		return fmt.Errorf("read next exits: %w", err)
	}
	var pending nextExits
	if err := json.Unmarshal(data, &pending); err != nil {
		return fmt.Errorf("出口预选损坏，请在概览清除后重试")
	}
	if err := activate(pending); err != nil {
		return err
	}
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) && logs != nil {
		logs.appendLine("无法清除已经使用的出口预选，请在概览中取消预选")
	}
	return nil
}

// Verify both owners against the exact generation being started. Never parse
// IDs from a tag or match by label. The compiled selector is checked separately.
func (pending nextExits) resolve(value model.Intent) map[string]string {
	if len(pending) == 0 {
		return nil
	}
	routes := make(map[string]model.Route)
	nodes := make(map[string]model.Node)
	for _, r := range value.Routes {
		if r.Enabled {
			routes[r.ID] = r
		}
	}
	for _, n := range value.Nodes {
		if n.Enabled {
			nodes[n.ID] = n
		}
	}
	result := make(map[string]string)
	for _, p := range pending {
		r, ok := routes[p.ID.Route]
		if !ok || r.SourceSubscription != p.ID.Subscription || p.Target == "" {
			continue
		}
		tag := compiler.RouteOutboundTag(r.ID)
		switch r.Kind {
		case "selector":
			if p.ID.UDP {
				continue
			}
			if p.Kind == "smart" {
				for _, cfg := range value.SelectorAutosForTarget(r.ID, false) {
					if compiler.RouteSmartPolicyOutboundTag(r.ID, false, cfg.ID) == p.Target {
						result[tag] = p.Target
						break
					}
				}
				continue
			}
			for _, member := range r.Members {
				child, found := routes[member]
				if found && child.Kind == p.Kind && child.SourceSubscription == p.Source && compiler.RouteOutboundTag(member) == p.Target {
					result[tag] = p.Target
				}
			}
		case "single":
			pool := r.PrimaryNodes()
			if p.ID.UDP {
				tag += "-udp"
				pool = r.UDPNodePool()
			}
			if len(pool) < 2 {
				continue
			}
			if p.Kind == "auto" && p.Target == tag+"-auto" {
				result[tag] = p.Target
			} else if p.Kind == "smart" {
				for _, cfg := range value.SelectorAutosForTarget(r.ID, p.ID.UDP) {
					if compiler.RouteSmartPolicyOutboundTag(r.ID, p.ID.UDP, cfg.ID) == p.Target {
						result[tag] = p.Target
						break
					}
				}
			} else if p.Kind == "node" {
				for _, id := range pool {
					if n, ok := nodes[id]; ok && n.SourceSubscription == p.Source && p.Target == tag+"-node-"+id {
						result[tag] = p.Target
					}
				}
			}
		}
	}
	return result
}

// sing-box selectors consult CacheFile before their JSON default. Override
// only the first lookup during startup, before any inbound can carry traffic.
// DNS, rule sets and non-selected groups keep using the real cache.
type startupSelectionCache struct {
	adapter.CacheFile
	targets map[string]string
}

func (c startupSelectionCache) LoadSelected(tag string) string {
	if target, ok := c.targets[tag]; ok {
		return target
	}
	return c.CacheFile.LoadSelected(tag)
}

func startWithExits(ctx context.Context, instance *box.Box, targets map[string]string) (*startupSelectionCache, error) {
	if len(targets) == 0 {
		return nil, instance.Start()
	}
	cache := service.FromContext[adapter.CacheFile](ctx)
	if cache == nil {
		return nil, fmt.Errorf("出口预选需要启用选择器缓存")
	}
	valid := make(map[string]string)
	for tag, target := range targets {
		outbound, _ := instance.Outbound().Outbound(tag)
		if selector, ok := outbound.(*group.Selector); ok && slices.Contains(selector.All(), target) {
			valid[tag] = target
		}
	}
	overlay := &startupSelectionCache{cache, valid}
	service.MustRegister[adapter.CacheFile](ctx, overlay)
	defer service.MustRegister[adapter.CacheFile](ctx, cache)
	if err := instance.Start(); err != nil {
		return nil, err
	}
	return overlay, nil
}

// Publish last choices only after the generation has been committed. A failed
// start followed by "cancel" must leave the previous selections intact.
func (e *boxEngine) confirmExits(logs *logBuffer) {
	if e == nil || e.initialExits == nil {
		return
	}
	initial := e.initialExits
	e.initialExits = nil
	for tag, target := range initial.targets {
		if err := initial.StoreSelected(tag, target); err != nil && logs != nil {
			logs.appendLine("已使用预选出口，但无法记住该选择")
		}
	}
}
