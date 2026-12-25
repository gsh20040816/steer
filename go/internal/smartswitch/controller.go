// SPDX-License-Identifier: GPL-3.0-or-later

package smartswitch

import (
	"context"
	"sync"
	"time"

	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
	"github.com/steer-org/steer/go/internal/telemetry"
)

const (
	defaultIntervalSeconds    = 30
	defaultFailThreshold      = 2
	defaultNetworkSettleDelay = 1200 * time.Millisecond
	defaultNetworkRetryDelay  = 1500 * time.Millisecond
)

// Status aliases telemetry.SmartSwitchStatus so telemetry stays free of
// Starlark/smartswitch dependencies.
type Status = telemetry.SmartSwitchStatus

// GroupSpec binds one validated SelectorAuto configuration to its exit group's
// selectable member IDs and compiled sing-box outbound tags.
type GroupSpec struct {
	Key        string
	GroupTag   string
	AutoTag    string
	Config     model.SelectorAuto
	Members    []string
	TargetTags map[string]string
}

func (s GroupSpec) resolvedKey() string {
	if s.Key != "" {
		return s.Key
	}
	return s.Config.PolicyKey()
}

func (s GroupSpec) resolvedGroupTag() string {
	if s.GroupTag != "" {
		return s.GroupTag
	}
	return compiler.RouteGroupOutboundTag(s.Config.Route, s.Config.UDP)
}

func (s GroupSpec) resolvedAutoTag() string {
	if s.AutoTag != "" {
		return s.AutoTag
	}
	return compiler.RouteSmartPolicyOutboundTag(s.Config.Route, s.Config.UDP, s.Config.ID)
}

func (s GroupSpec) resolvedTargetTag(targetID string) string {
	if s.TargetTags != nil {
		if tag, ok := s.TargetTags[targetID]; ok && tag != "" {
			return tag
		}
	}
	return compiler.RouteOutboundTag(targetID)
}

// ApplyFunc applies a new selection to the inner sing-box smart selector.
// isStartup is true on the initial startup probe so callers can avoid wiping
// persisted DNS cache on cold start.
type ApplyFunc func(groupTag, autoTag, targetID, targetTag, detail string, isStartup bool) error

// CurrentFunc returns the currently selected outbound tag inside autoTag,
// allowing the controller to detect and repair external Clash API drift.
type CurrentFunc func(autoTag string) string

// ControllerOptions customizes timing, drift reconciliation, and active-only
// probing (defaults are tuned for real macOS Wi-Fi transitions; tests can
// shorten delays).
type ControllerOptions struct {
	Current            CurrentFunc
	OuterSelected      CurrentFunc
	NetworkSettleDelay time.Duration
	NetworkRetryDelay  time.Duration
}

type triggerSignal struct {
	reason    string
	immediate bool
}

type groupWorker struct {
	spec     GroupSpec
	key      string
	groupTag string
	autoTag  string
	wake     chan triggerSignal
}

// Controller manages background and event-driven smart-switch evaluations for
// every configured SelectorAuto policy in one active runtime.
type Controller struct {
	dialer        Dialer
	apply         ApplyFunc
	current       CurrentFunc
	outerSelected CurrentFunc
	settleDelay   time.Duration
	retryDelay    time.Duration
	workers       map[string]*groupWorker
	byAutoTag     map[string]*groupWorker

	cancel context.CancelFunc
	wg     sync.WaitGroup

	mu     sync.RWMutex
	status map[string]Status
}

// ExtractSpecs collects enabled SelectorAuto configurations paired with their
// exit group's enabled member IDs and compiled sing-box outbound tags.
func ExtractSpecs(value model.Intent) []GroupSpec {
	if len(value.Main.SelectorAutos) == 0 {
		return nil
	}
	routes := make(map[string]model.Route, len(value.Routes))
	for _, r := range value.Routes {
		if r.Enabled {
			routes[r.ID] = r
		}
	}
	nodes := make(map[string]model.Node, len(value.Nodes))
	for _, n := range value.Nodes {
		if n.Enabled {
			nodes[n.ID] = n
		}
	}
	specs := make([]GroupSpec, 0, len(value.Main.SelectorAutos))
	for _, cfg := range value.Main.SelectorAutos {
		route, ok := routes[cfg.Route]
		if !ok {
			continue
		}
		var members []string
		targetTags := map[string]string{}
		switch route.Kind {
		case "selector":
			if cfg.UDP {
				continue
			}
			for _, m := range route.Members {
				if _, exists := routes[m]; exists {
					members = append(members, m)
					targetTags[m] = compiler.RouteOutboundTag(m)
				}
			}
			if len(members) < 2 {
				continue
			}
		case "single":
			pool := route.PrimaryNodes()
			if cfg.UDP {
				pool = route.UDPNodePool()
			}
			for _, id := range pool {
				if _, exists := nodes[id]; exists {
					members = append(members, id)
					targetTags[id] = compiler.RouteMemberOutboundTag(route.ID, id, cfg.UDP)
				}
			}
			if len(members) < 2 {
				continue
			}
			members = append(members, model.SelectorAutoURLTestTarget)
			targetTags[model.SelectorAutoURLTestTarget] = compiler.RouteURLTestOutboundTag(route.ID, cfg.UDP)
		default:
			continue
		}
		specs = append(specs, GroupSpec{
			Key:        cfg.PolicyKey(),
			GroupTag:   compiler.RouteGroupOutboundTag(cfg.Route, cfg.UDP),
			AutoTag:    compiler.RouteSmartPolicyOutboundTag(cfg.Route, cfg.UDP, cfg.ID),
			Config:     cfg,
			Members:    members,
			TargetTags: targetTags,
		})
	}
	return specs
}

func StartController(parent context.Context, specs []GroupSpec, dialer Dialer, apply ApplyFunc) *Controller {
	return StartControllerWithOptions(parent, specs, dialer, apply, ControllerOptions{})
}

func StartControllerWithOptions(parent context.Context, specs []GroupSpec, dialer Dialer, apply ApplyFunc, opts ControllerOptions) *Controller {
	if len(specs) == 0 || dialer == nil || apply == nil {
		return nil
	}
	settle := opts.NetworkSettleDelay
	if settle <= 0 {
		settle = defaultNetworkSettleDelay
	}
	retry := opts.NetworkRetryDelay
	if retry <= 0 {
		retry = defaultNetworkRetryDelay
	}
	ctx, cancel := context.WithCancel(parent)
	c := &Controller{
		dialer:        dialer,
		apply:         apply,
		current:       opts.Current,
		outerSelected: opts.OuterSelected,
		settleDelay:   settle,
		retryDelay:    retry,
		workers:       make(map[string]*groupWorker, len(specs)),
		byAutoTag:     make(map[string]*groupWorker, len(specs)),
		cancel:        cancel,
		status:        make(map[string]Status, len(specs)),
	}
	for _, spec := range specs {
		key := spec.resolvedKey()
		groupTag := spec.resolvedGroupTag()
		autoTag := spec.resolvedAutoTag()
		w := &groupWorker{
			spec:     spec,
			key:      key,
			groupTag: groupTag,
			autoTag:  autoTag,
			wake:     make(chan triggerSignal, 1),
		}
		c.workers[key] = w
		c.byAutoTag[autoTag] = w
		active := opts.OuterSelected == nil || opts.OuterSelected(groupTag) == autoTag
		detail := "等待首次探测…"
		if !active {
			detail = "待命（切换到此策略时自动探测）"
		}
		c.status[key] = Status{
			RouteID:    spec.Config.Route,
			PolicyID:   spec.Config.ID,
			PolicyName: spec.Config.DisplayName(),
			UDP:        spec.Config.UDP,
			GroupTag:   groupTag,
			AutoTag:    autoTag,
			Active:     active,
			Mode:       spec.Config.Mode,
			Target:     spec.Config.Fallback,
			TargetTag:  spec.resolvedTargetTag(spec.Config.Fallback),
			Detail:     detail,
		}
		c.wg.Add(1)
		go c.runWorker(ctx, w)
	}
	return c
}

// Cancel signals all probe workers to abort immediately without waiting.
func (c *Controller) Cancel() {
	if c == nil {
		return
	}
	c.cancel()
}

// Stop cancels all probe workers and waits for clean shutdown.
func (c *Controller) Stop() {
	if c == nil {
		return
	}
	c.cancel()
	c.wg.Wait()
}

// Trigger schedules an evaluation across all smart-switch groups.
func (c *Controller) Trigger(reason string, immediate bool) {
	if c == nil {
		return
	}
	for _, w := range c.workers {
		enqueueTrigger(w.wake, triggerSignal{reason: reason, immediate: immediate})
	}
}

// TriggerRoute schedules an evaluation for one specific policy key.
func (c *Controller) TriggerRoute(routeID, reason string, immediate bool) bool {
	if c == nil {
		return false
	}
	w, ok := c.workers[routeID]
	if !ok {
		return false
	}
	enqueueTrigger(w.wake, triggerSignal{reason: reason, immediate: immediate})
	return true
}

// TriggerAutoTag schedules an evaluation for the policy owning autoTag.
func (c *Controller) TriggerAutoTag(autoTag, reason string, immediate bool) bool {
	if c == nil {
		return false
	}
	w, ok := c.byAutoTag[autoTag]
	if !ok {
		return false
	}
	enqueueTrigger(w.wake, triggerSignal{reason: reason, immediate: immediate})
	return true
}

// NotifyGroupSelection updates active flags for policies on groupTag after an
// outer selector change, immediately probing the newly selected smart policy
// while pausing inactive ones.
func (c *Controller) NotifyGroupSelection(groupTag, selectedTag string) {
	if c == nil || groupTag == "" {
		return
	}
	var toWake *groupWorker
	c.mu.Lock()
	for _, w := range c.workers {
		if w.groupTag != groupTag {
			continue
		}
		st := c.status[w.key]
		if w.autoTag == selectedTag {
			st.Active = true
			toWake = w
		} else {
			st.Active = false
			if st.LastCheckedUnix == 0 {
				st.Detail = "待命（切换到此策略时自动探测）"
			}
		}
		c.status[w.key] = st
	}
	c.mu.Unlock()
	if toWake != nil {
		enqueueTrigger(toWake.wake, triggerSignal{reason: "selected", immediate: true})
	}
}

func enqueueTrigger(ch chan triggerSignal, sig triggerSignal) {
	select {
	case ch <- sig:
	default:
		select {
		case prev := <-ch:
			if prev.immediate {
				sig.immediate = true
			}
		default:
		}
		select {
		case ch <- sig:
		default:
		}
	}
}

// Snapshot returns a copy of the latest status for every smart-switch group,
// keyed by selector route ID.
func (c *Controller) Snapshot() map[string]Status {
	if c == nil {
		return nil
	}
	c.mu.RLock()
	defer c.mu.RUnlock()
	if len(c.status) == 0 {
		return nil
	}
	out := make(map[string]Status, len(c.status))
	for k, v := range c.status {
		out[k] = v
	}
	return out
}

func waitOrCancel(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		return ctx.Err() == nil
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func (c *Controller) runWorker(ctx context.Context, w *groupWorker) {
	defer c.wg.Done()

	interval := time.Duration(w.spec.Config.IntervalSeconds) * time.Second
	if interval <= 0 {
		interval = defaultIntervalSeconds * time.Second
	}
	threshold := w.spec.Config.FailThreshold
	if threshold <= 0 {
		threshold = defaultFailThreshold
	}
	evalBudget := maxRulesEvalDuration
	if interval < evalBudget {
		evalBudget = interval
	}

	activeTarget := ""
	pendingTarget := ""
	pendingCount := 0

	evalWithBudget := func() EvalResult {
		ectx, ecancel := context.WithTimeout(ctx, evalBudget)
		defer ecancel()
		return Evaluate(ectx, c.dialer, w.spec.Members, w.spec.Config)
	}

	isOuterActive := func() bool {
		if c.outerSelected == nil {
			return true
		}
		return c.outerSelected(w.groupTag) == w.autoTag
	}

	markStandby := func() {
		c.mu.Lock()
		if st, ok := c.status[w.key]; ok {
			st.Active = false
			if st.LastCheckedUnix == 0 {
				st.Detail = "待命（切换到此策略时自动探测）"
			}
			c.status[w.key] = st
		}
		c.mu.Unlock()
	}

	evaluateOnce := func(reason string, immediate bool) {
		if !isOuterActive() {
			markStandby()
			return
		}
		isStartup := reason == "startup"
		isNetworkChange := reason == "network-change"
		if isNetworkChange {
			if !waitOrCancel(ctx, c.settleDelay) {
				return
			}
			if !isOuterActive() {
				markStandby()
				return
			}
		}

		res := evalWithBudget()
		if ctx.Err() != nil {
			return
		}
		if !isOuterActive() {
			markStandby()
			return
		}
		// On network changes, a freshly-associated Wi-Fi may take 1-2s before
		// ARP/DHCP/gateway DNS respond. If we got a miss/fallback, retry
		// briefly instead of immediately snapping to fallback for 2*interval.
		if isNetworkChange && (res.UsedFallback || res.Error != "") && threshold > 1 {
			for attempt := 1; attempt < threshold; attempt++ {
				if !waitOrCancel(ctx, c.retryDelay) {
					return
				}
				if !isOuterActive() {
					markStandby()
					return
				}
				retryRes := evalWithBudget()
				if ctx.Err() != nil {
					return
				}
				if !isOuterActive() {
					markStandby()
					return
				}
				res = retryRes
				if !res.UsedFallback && res.Error == "" {
					break
				}
			}
		}

		chosen := res.Target
		if chosen == "" {
			chosen = w.spec.Config.Fallback
		}

		appliedTarget := activeTarget
		switch {
		case activeTarget == "" || immediate:
			appliedTarget = chosen
			pendingTarget = ""
			pendingCount = 0
		case chosen == activeTarget:
			pendingTarget = ""
			pendingCount = 0
		default:
			if chosen == pendingTarget {
				pendingCount++
			} else {
				pendingTarget = chosen
				pendingCount = 1
			}
			if pendingCount >= threshold {
				appliedTarget = chosen
				pendingTarget = ""
				pendingCount = 0
			}
		}

		targetTag := w.spec.resolvedTargetTag(appliedTarget)
		needsApply := appliedTarget != activeTarget
		if !needsApply && c.current != nil {
			if actual := c.current(w.autoTag); actual != "" && actual != targetTag {
				needsApply = true
			}
		}

		if needsApply {
			if err := c.apply(w.groupTag, w.autoTag, appliedTarget, targetTag, res.Detail, isStartup); err == nil {
				activeTarget = appliedTarget
			} else if res.Error == "" {
				res.Error = err.Error()
			}
		}

		reportedTarget := activeTarget
		reportedTag := ""
		if reportedTarget != "" {
			reportedTag = w.spec.resolvedTargetTag(reportedTarget)
		} else if c.current != nil {
			reportedTag = c.current(w.autoTag)
		}
		if reportedTarget == "" && reportedTag == "" {
			reportedTarget = w.spec.Config.Fallback
			reportedTag = w.spec.resolvedTargetTag(reportedTarget)
		}

		c.mu.Lock()
		c.status[w.key] = Status{
			RouteID:         w.spec.Config.Route,
			PolicyID:        w.spec.Config.ID,
			PolicyName:      w.spec.Config.DisplayName(),
			UDP:             w.spec.Config.UDP,
			GroupTag:        w.groupTag,
			AutoTag:         w.autoTag,
			Active:          isOuterActive(),
			Mode:            w.spec.Config.Mode,
			Target:          reportedTarget,
			TargetTag:       reportedTag,
			MatchedRule:     res.MatchedRule,
			Detail:          res.Detail,
			Error:           res.Error,
			UsedFallback:    res.UsedFallback,
			LastTrigger:     reason,
			LastCheckedUnix: time.Now().Unix(),
			LatencyMS:       res.LatencyMS,
		}
		c.mu.Unlock()
	}

	evaluateOnce("startup", true)

	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case sig := <-w.wake:
			evaluateOnce(sig.reason, sig.immediate)
			ticker.Reset(interval)
		case <-ticker.C:
			evaluateOnce("interval", false)
		}
	}
}
