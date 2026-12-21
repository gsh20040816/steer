// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"encoding/json"
	"errors"
	"strings"

	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	macosplatform "github.com/gsh20040816/steer/go/internal/platform/macos"
	"github.com/gsh20040816/steer/go/internal/subscription"
)

// Inspection never prepares a generation, resolves peers, opens a listener or
// updates the saved intent. Only the provider can report an actual engine input.
func previewConfiguration(paths EnvironmentPaths, raw string) OperationResponse {
	preview, err := buildConfigurationPreview(paths, raw)
	if err != nil {
		return errResp(err.Error())
	}
	return inspectionPayload(preview.doc, false)
}

type configurationPreview struct {
	doc   map[string]any
	value model.Intent
	geo   []compiler.GeoRuleSet
}

// Preview and diagnostics must consume identical input, including synthetic platform rules.
func buildConfigurationPreview(paths EnvironmentPaths, raw string) (configurationPreview, error) {
	if len(raw) == 0 || len(raw) > maxDocumentBytes {
		return configurationPreview{}, errors.New("配置为空或超出大小限制")
	}
	intent, err := model.DecodeJSON(strings.NewReader(raw))
	if err != nil {
		return configurationPreview{}, errors.New("请先检查工作副本格式")
	}
	intent, _ = subscription.PruneOrphanPolicyObjects(intent)
	if paths.StateDirectory != "" {
		intent, err = macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Complete(intent)
		if err != nil {
			return configurationPreview{}, errors.New("无法合并本地的订阅节点，请检查订阅")
		}
	}
	if !macosplatform.ValidateWithGeoDataDirectory(intent, paths.GeoDataDirectory).OK {
		return configurationPreview{}, errors.New("工作副本校验失败，请先检查配置")
	}
	plan := macosplatform.NewPlan(intent)
	output := compiler.Compile(intent, plan.NECompilerOptions(paths.StateDirectory, paths.GeoDataDirectory))
	// Recreate the JSON representation read by the provider before applying the
	// same platform defaults. Keep WG endpoints and the control port unresolved.
	data, err := json.Marshal(output.SingBox)
	if err != nil {
		return configurationPreview{}, errors.New("无法生成配置")
	}
	var doc map[string]any
	if json.Unmarshal(data, &doc) != nil {
		return configurationPreview{}, errors.New("无法读取候选配置")
	}
	if id := findEnabledDirectRouteID(intent); id != "" {
		macosplatform.InjectNECaptiveAndLocalRules(doc, compiler.RouteOutboundTag(id))
	}
	return configurationPreview{doc: doc, value: intent, geo: output.GeoRuleSets}, nil
}

func (m *TunnelManager) inspectLoadedConfiguration() OperationResponse {
	m.mu.Lock()
	var data []byte
	if m.engine != nil {
		data = m.engine.configInput
	}
	m.mu.Unlock()
	var doc map[string]any
	if len(data) == 0 || json.Unmarshal(data, &doc) != nil {
		return errResp("当前没有已加载的配置")
	}
	return inspectionPayload(doc, true)
}

func inspectionPayload(doc map[string]any, loaded bool) OperationResponse {
	if doc == nil {
		return errResp("无法读取配置")
	}
	redactInspection(doc)
	return okPayload(map[string]any{"loaded": loaded, "configuration": doc})
}

// Mask before crossing the provider boundary. No raw subscription files,
// token-bearing rule set URLs or tunnel credentials are returned to the UI.
func redactInspection(value any) {
	switch obj := value.(type) {
	case map[string]any:
		for key, item := range obj {
			switch strings.ToLower(key) {
			case "password", "username", "user", "uuid", "private_key", "pre_shared_key",
				"preshared_key", "private_key_passphrase", "auth_str", "auth", "secret", "token",
				"url", "path", "initial_path", "service_name", "headers", "plugin_opts", "extra_args", "executable_path", "data_directory",
				"key", "short_id", "public_key", "host_key", "client_key", "authorization":
				obj[key] = "••••"
			case "obfs":
				if _, ok := item.(string); ok {
					obj[key] = "••••"
				} else {
					redactInspection(item)
				}
			default:
				redactInspection(item)
			}
		}
	case []any:
		for _, item := range obj {
			redactInspection(item)
		}
	}
}
