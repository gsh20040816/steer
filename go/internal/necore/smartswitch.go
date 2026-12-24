// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/protocol/group"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/steer-org/steer/go/internal/compiler"
	model "github.com/steer-org/steer/go/internal/intent"
	"github.com/steer-org/steer/go/internal/smartswitch"
	"github.com/steer-org/steer/go/internal/telemetry"
)

type neSmartSwitchDialer struct {
	outbound adapter.Outbound
	platform *NEPlatformInterface
}

func (d neSmartSwitchDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if d.outbound == nil {
		return nil, fmt.Errorf("direct outbound unavailable")
	}
	dest := M.ParseSocksaddr(address)
	if !dest.IsValid() {
		return nil, fmt.Errorf("invalid probe destination %q", address)
	}
	return d.outbound.DialContext(ctx, network, dest)
}

func (d neSmartSwitchDialer) WANInfo() smartswitch.WANInfo {
	if d.platform != nil {
		return d.platform.WANInfo()
	}
	return smartswitch.ReadInterfaceWANInfo("")
}

type smartSwitchProbeRequest struct {
	Config  model.SelectorAuto `json:"config"`
	Members []string           `json:"members"`
}

func (m *TunnelManager) stopSmartSwitchLocked() {
	if m.smartSwitch != nil {
		ctrl := m.smartSwitch
		m.smartSwitch = nil
		ctrl.Stop()
	}
}

func (m *TunnelManager) startSmartSwitchIfNeededLocked(value model.Intent) {
	m.stopSmartSwitchLocked()
	if m.engine == nil || m.engine.box == nil {
		return
	}
	specs := smartswitch.ExtractSpecs(value)
	if len(specs) == 0 {
		return
	}

	var dialer smartswitch.Dialer
	if directID := findEnabledDirectRouteID(value); directID != "" {
		if directOB, ok := m.engine.box.Outbound().Outbound(compiler.RouteOutboundTag(directID)); ok && directOB != nil {
			dialer = neSmartSwitchDialer{outbound: directOB, platform: m.platform}
		}
	}
	if dialer == nil {
		ifaceName := ""
		if m.platform != nil {
			ifaceName = m.platform.WANInfo().Interface
		}
		if m.logs != nil {
			m.logs.appendLine("smart-switch: 未找到启用的 direct 出站，回退到物理网卡直连拨号")
		}
		dialer = smartswitch.SystemDirectDialer{InterfaceName: ifaceName}
	}

	engine := m.engine
	logs := m.logs
	applyFn := func(groupTag, autoTag, targetID, targetTag, detail string, isStartup bool) error {
		return applySmartSwitchToEngine(engine, logs, groupTag, autoTag, targetID, targetTag, detail, isStartup)
	}
	currentFn := func(tag string) string {
		return currentSmartSwitchSelection(engine, tag)
	}
	m.smartSwitch = smartswitch.StartControllerWithOptions(
		engine.runContext,
		specs,
		dialer,
		applyFn,
		smartswitch.ControllerOptions{
			Current:       currentFn,
			OuterSelected: currentFn,
		},
	)
}

func currentSmartSwitchSelection(engine *boxEngine, autoTag string) string {
	if engine == nil || engine.box == nil {
		return ""
	}
	innerOB, ok := engine.box.Outbound().Outbound(autoTag)
	if !ok || innerOB == nil {
		return ""
	}
	innerSel, ok := innerOB.(*group.Selector)
	if !ok {
		return ""
	}
	if sel := innerSel.Selected("tcp"); sel != nil {
		return sel.Tag()
	}
	return ""
}

func applySmartSwitchToEngine(
	engine *boxEngine,
	logs *logBuffer,
	groupTag, autoTag, targetID, targetTag, detail string,
	isStartup bool,
) error {
	if engine == nil || engine.box == nil {
		return fmt.Errorf("tunnel engine is not running")
	}
	innerOB, ok := engine.box.Outbound().Outbound(autoTag)
	if !ok || innerOB == nil {
		return fmt.Errorf("smart-switch outbound %q not found", autoTag)
	}
	innerSel, ok := innerOB.(*group.Selector)
	if !ok {
		return fmt.Errorf("smart-switch outbound %q is not a selector", autoTag)
	}

	prevTag := ""
	if sel := innerSel.Selected("tcp"); sel != nil {
		prevTag = sel.Tag()
	}
	if prevTag == targetTag {
		return nil
	}
	if !innerSel.SelectOutbound(targetTag) {
		return fmt.Errorf("smart-switch target %q not in %q", targetTag, autoTag)
	}

	// Only clear DNS cache when the effective exit genuinely changed after
	// startup; never wipe persisted cache.db entries during cold start/reload.
	if !isStartup && prevTag != "" {
		if outerOB, found := engine.box.Outbound().Outbound(groupTag); found {
			if outerSel, isSel := outerOB.(*group.Selector); isSel {
				if sel := outerSel.Selected("tcp"); sel != nil && sel.Tag() == autoTag {
					if engine.dnsRouter != nil {
						engine.dnsRouter.ClearCache()
					}
				}
			}
		}
	}
	if logs != nil {
		logs.appendLine(fmt.Sprintf("smart-switch [%s]: %s → %s (%s)", groupTag, prevTag, targetID, detail))
	}
	return nil
}

func (m *TunnelManager) smartSwitchSnapshot() map[string]telemetry.SmartSwitchStatus {
	m.mu.Lock()
	ctrl := m.smartSwitch
	m.mu.Unlock()
	if ctrl == nil {
		return nil
	}
	return ctrl.Snapshot()
}

func (m *TunnelManager) isInternalSmartSwitchGroupLocked(groupTag string) bool {
	clean := strings.TrimSpace(groupTag)
	if clean == "" {
		return false
	}
	for _, cfg := range m.activeValue.Main.SelectorAutos {
		if compiler.RouteSmartPolicyOutboundTag(cfg.Route, cfg.UDP, cfg.ID) == clean {
			return true
		}
	}
	return false
}

func (m *TunnelManager) notifySmartSwitchSelection(groupTag, selectedTag string) {
	m.mu.Lock()
	ctrl := m.smartSwitch
	m.mu.Unlock()
	if ctrl != nil {
		ctrl.NotifyGroupSelection(strings.TrimSpace(groupTag), strings.TrimSpace(selectedTag))
	}
}

func (m *TunnelManager) triggerSmartSwitch(routeID string) OperationResponse {
	m.mu.Lock()
	ctrl := m.smartSwitch
	m.mu.Unlock()
	if ctrl == nil {
		return okPayload(map[string]any{"smart_switches": map[string]telemetry.SmartSwitchStatus{}})
	}
	clean := strings.TrimSpace(routeID)
	if clean != "" {
		if !ctrl.TriggerRoute(clean, "manual", true) && !ctrl.TriggerAutoTag(clean, "manual", true) {
			return errResp("该出口组未启用智能切换")
		}
	} else {
		ctrl.Trigger("manual", true)
	}
	return okPayload(map[string]any{"smart_switches": ctrl.Snapshot()})
}

func (m *TunnelManager) probeSmartSwitchLive(req OperationRequest) OperationResponse {
	var input smartSwitchProbeRequest
	if err := json.Unmarshal([]byte(req.Document), &input); err != nil {
		return errResp("解析探针请求失败：" + err.Error())
	}
	m.mu.Lock()
	engine := m.engine
	value := m.activeValue
	plat := m.platform
	m.mu.Unlock()

	var dialer smartswitch.Dialer = smartswitch.SystemDirectDialer{}
	if engine != nil && engine.box != nil {
		if directID := findEnabledDirectRouteID(value); directID != "" {
			if directOB, ok := engine.box.Outbound().Outbound(compiler.RouteOutboundTag(directID)); ok && directOB != nil {
				dialer = neSmartSwitchDialer{outbound: directOB, platform: plat}
			}
		}
	}
	return runSmartSwitchProbe(dialer, input)
}

func handleOfflineSmartSwitchProbe(ctx context.Context, rawDoc string) OperationResponse {
	var input smartSwitchProbeRequest
	if err := json.Unmarshal([]byte(rawDoc), &input); err != nil {
		return errResp("解析探针请求失败：" + err.Error())
	}
	ifaceName := ""
	if primary := detectPrimaryPhysicalInterface(); primary != nil {
		ifaceName = primary.Name
	}
	return runSmartSwitchProbeWithContext(ctx, smartswitch.SystemDirectDialer{InterfaceName: ifaceName}, input)
}

func runSmartSwitchProbe(dialer smartswitch.Dialer, input smartSwitchProbeRequest) OperationResponse {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	return runSmartSwitchProbeWithContext(ctx, dialer, input)
}

func runSmartSwitchProbeWithContext(ctx context.Context, dialer smartswitch.Dialer, input smartSwitchProbeRequest) OperationResponse {
	var firstErr string
	model.ValidateSelectorAutoEntry(input.Config, input.Members, func(reason string) {
		if firstErr == "" {
			firstErr = reason
		}
	}, nil)
	if firstErr != "" {
		return errResp("探针配置无效：" + firstErr)
	}
	res := smartswitch.Evaluate(ctx, dialer, input.Members, input.Config)
	return okPayload(struct {
		smartswitch.EvalResult
		WAN smartswitch.WANInfo `json:"wan"`
	}{
		EvalResult: res,
		WAN:        dialer.WANInfo(),
	})
}
