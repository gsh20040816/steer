// SPDX-License-Identifier: GPL-3.0-or-later

package smartswitch

import (
	"context"
	"errors"
	"fmt"
	"runtime/metrics"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	model "github.com/steer-org/steer/go/internal/intent"
	"go.starlark.net/starlark"
	"go.starlark.net/starlarkstruct"
	"go.starlark.net/syntax"
)

const (
	maxScriptSteps          = 50_000
	maxScriptDuration       = 5 * time.Second
	maxScriptNetCalls       = 8
	maxScriptHeapDeltaBytes = 128 << 20
)

func liveHeapBytes() uint64 {
	samples := [1]metrics.Sample{{Name: "/memory/classes/heap/objects:bytes"}}
	metrics.Read(samples[:])
	if samples[0].Value.Kind() == metrics.KindUint64 {
		return samples[0].Value.Uint64()
	}
	return 0
}

var starlarkOptions = syntax.FileOptions{
	Set:             true,
	TopLevelControl: true,
	GlobalReassign:  true,
}

func init() {
	model.SelectorAutoScriptValidator = ValidateStarlarkScript
}

// ValidateStarlarkScript performs static syntax and contract validation for a
// Starlark smart-switch probe script without executing it.
func ValidateStarlarkScript(src string) error {
	if strings.TrimSpace(src) == "" {
		return fmt.Errorf("脚本不能为空")
	}
	if len(src) > model.MaxSelectorAutoScriptBytes {
		return fmt.Errorf("脚本超过 %d 字节上限", model.MaxSelectorAutoScriptBytes)
	}
	file, err := starlarkOptions.Parse("probe.star", src, 0)
	if err != nil {
		return fmt.Errorf("Starlark 语法错误：%w", err)
	}
	hasSelect := false
	for _, stmt := range file.Stmts {
		switch node := stmt.(type) {
		case *syntax.LoadStmt:
			return fmt.Errorf("脚本不允许使用 load 语句")
		case *syntax.DefStmt:
			if node.Name != nil && node.Name.Name == "select" {
				if len(node.Params) == 0 {
					return fmt.Errorf("select 函数必须接收 ctx 参数，例如 def select(ctx):")
				}
				hasSelect = true
			}
		}
	}
	if !hasSelect {
		return fmt.Errorf("脚本必须定义顶层函数 def select(ctx):")
	}
	return nil
}

// EvaluateScript executes a sandboxed Starlark probe script defining
// `def select(ctx): ...` and validates that its return value is a member of
// the selector route. Any runtime error, timeout, or invalid return falls back
// safely to cfg.Fallback.
func EvaluateScript(parent context.Context, dialer Dialer, members []string, cfg model.SelectorAuto) EvalResult {
	start := time.Now()
	fallback := func(errMsg, detail string) EvalResult {
		return EvalResult{
			Target:       cfg.Fallback,
			Detail:       detail,
			Error:        errMsg,
			UsedFallback: true,
			LatencyMS:    int(time.Since(start).Milliseconds()),
		}
	}

	if err := ValidateStarlarkScript(cfg.Script); err != nil {
		return fallback(err.Error(), "脚本校验失败，使用兜底出口")
	}

	ctx, cancel := context.WithTimeout(parent, maxScriptDuration)
	defer cancel()

	var logs []string
	thread := &starlark.Thread{
		Name: "steer-smartswitch",
		Print: func(_ *starlark.Thread, msg string) {
			if len(logs) < 8 && len(msg) <= 256 {
				logs = append(logs, strings.TrimSpace(msg))
			}
		},
	}
	thread.SetMaxExecutionSteps(maxScriptSteps)

	baseHeap := liveHeapBytes()

	done := make(chan struct{})
	defer close(done)
	go func() {
		memTick := time.NewTicker(100 * time.Millisecond)
		defer memTick.Stop()
		for {
			select {
			case <-ctx.Done():
				thread.Cancel("script timeout")
				return
			case <-memTick.C:
				if baseHeap > 0 {
					curHeap := liveHeapBytes()
					if curHeap > baseHeap+maxScriptHeapDeltaBytes {
						thread.Cancel("script memory limit exceeded")
						return
					}
				}
			case <-done:
				return
			}
		}
	}()

	globals, err := starlark.ExecFileOptions(&starlarkOptions, thread, "probe.star", cfg.Script, nil)
	if err != nil {
		return fallback(formatStarlarkErr(err), "脚本初始化失败，使用兜底出口")
	}
	selectVal, ok := globals["select"]
	if !ok {
		return fallback("缺少 select(ctx) 函数", "脚本缺少入口函数，使用兜底出口")
	}
	if _, callable := selectVal.(starlark.Callable); !callable {
		return fallback("select 不是可调用函数", "脚本入口无效，使用兜底出口")
	}

	ctxObj := buildScriptContext(ctx, dialer, members, cfg.Fallback)
	ret, err := starlark.Call(thread, selectVal, starlark.Tuple{ctxObj}, nil)
	if err != nil {
		return fallback(formatStarlarkErr(err), "脚本执行失败，使用兜底出口")
	}

	elapsed := int(time.Since(start).Milliseconds())
	if ret == starlark.None {
		detail := "脚本返回 None，使用兜底出口"
		if len(logs) > 0 {
			detail = strings.Join(logs, "；")
		}
		return EvalResult{
			Target:       cfg.Fallback,
			Detail:       detail,
			UsedFallback: true,
			LatencyMS:    elapsed,
		}
	}
	strVal, ok := ret.(starlark.String)
	if !ok {
		return fallback(fmt.Sprintf("select(ctx) 必须返回出口 ID 字符串或 None，实际返回 %s", ret.Type()), "脚本返回值类型错误，使用兜底出口")
	}
	chosen := strings.TrimSpace(string(strVal))
	if chosen == "" {
		return EvalResult{
			Target:       cfg.Fallback,
			Detail:       "脚本返回空字符串，使用兜底出口",
			UsedFallback: true,
			LatencyMS:    elapsed,
		}
	}
	if !slices.Contains(members, chosen) {
		return fallback(fmt.Sprintf("脚本返回的出口 %q 不在当前出口组成员内", chosen), "脚本返回未知出口，使用兜底出口")
	}
	detail := fmt.Sprintf("脚本选择 %s (%dms)", chosen, elapsed)
	if len(logs) > 0 {
		detail = strings.Join(logs, "；")
	}
	return EvalResult{
		Target:      chosen,
		MatchedRule: "脚本",
		Detail:      detail,
		LatencyMS:   elapsed,
	}
}

func formatStarlarkErr(err error) string {
	var evalErr *starlark.EvalError
	if errors.As(err, &evalErr) {
		return strings.TrimSpace(evalErr.Msg)
	}
	return strings.TrimSpace(err.Error())
}

func buildScriptContext(ctx context.Context, dialer Dialer, members []string, fallbackID string) *starlarkstruct.Struct {
	var netCalls atomic.Int32
	consumeCall := func() error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if netCalls.Add(1) > maxScriptNetCalls {
			return fmt.Errorf("单次脚本探测网络调用超过上限（%d 次）", maxScriptNetCalls)
		}
		return nil
	}

	dnsFn := starlark.NewBuiltin("dns", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		var server, domain string
		qtype := "A"
		timeoutMS := 1000
		if err := starlark.UnpackArgs("dns", args, kwargs, "server", &server, "domain", &domain, "qtype?", &qtype, "timeout_ms?", &timeoutMS); err != nil {
			return nil, err
		}
		if err := consumeCall(); err != nil {
			return nil, err
		}
		res := ProbeDNS(ctx, dialer, server, 0, domain, qtype, time.Duration(timeoutMS)*time.Millisecond)
		return starlarkstruct.FromStringDict(starlarkstruct.Default, starlark.StringDict{
			"ok":         starlark.Bool(res.OK),
			"rcode":      starlark.String(res.Rcode),
			"ips":        stringList(res.IPs),
			"answers":    stringList(res.Answers),
			"latency_ms": starlark.MakeInt(res.LatencyMS),
			"error":      starlark.String(res.Error),
		}), nil
	})

	tcpFn := starlark.NewBuiltin("tcp", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		var host string
		var port int
		timeoutMS := 800
		if err := starlark.UnpackArgs("tcp", args, kwargs, "host", &host, "port", &port, "timeout_ms?", &timeoutMS); err != nil {
			return nil, err
		}
		if err := consumeCall(); err != nil {
			return nil, err
		}
		res := ProbeTCP(ctx, dialer, host, port, time.Duration(timeoutMS)*time.Millisecond)
		return starlarkstruct.FromStringDict(starlarkstruct.Default, starlark.StringDict{
			"ok":         starlark.Bool(res.OK),
			"latency_ms": starlark.MakeInt(res.LatencyMS),
			"error":      starlark.String(res.Error),
		}), nil
	})

	httpFn := starlark.NewBuiltin("http", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		var rawURL string
		timeoutMS := 1500
		insecure := false
		tlsSHA256 := ""
		if err := starlark.UnpackArgs("http", args, kwargs, "url", &rawURL, "timeout_ms?", &timeoutMS, "insecure?", &insecure, "tls_sha256?", &tlsSHA256); err != nil {
			return nil, err
		}
		if err := consumeCall(); err != nil {
			return nil, err
		}
		res := ProbeHTTP(ctx, dialer, rawURL, tlsSHA256, insecure, time.Duration(timeoutMS)*time.Millisecond)
		headers := starlark.NewDict(len(res.Headers))
		for k, v := range res.Headers {
			_ = headers.SetKey(starlark.String(k), starlark.String(v))
		}
		return starlarkstruct.FromStringDict(starlarkstruct.Default, starlark.StringDict{
			"ok":          starlark.Bool(res.OK),
			"status":      starlark.MakeInt(res.Status),
			"headers":     headers,
			"cert_sha256": starlark.String(res.CertSHA256),
			"body":        starlark.String(res.Body),
			"latency_ms":  starlark.MakeInt(res.LatencyMS),
			"error":       starlark.String(res.Error),
		}), nil
	})

	wanFn := starlark.NewBuiltin("wan", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		if err := starlark.UnpackArgs("wan", args, kwargs); err != nil {
			return nil, err
		}
		wan := dialer.WANInfo()
		return starlarkstruct.FromStringDict(starlarkstruct.Default, starlark.StringDict{
			"interface": starlark.String(wan.Interface),
			"ips":       stringList(wan.IPs),
			"cidrs":     stringList(wan.CIDRs),
		}), nil
	})

	subnetFn := starlark.NewBuiltin("in_subnet", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		var cidr string
		if err := starlark.UnpackArgs("in_subnet", args, kwargs, "cidr", &cidr); err != nil {
			return nil, err
		}
		return starlark.Bool(ProbeSubnet(dialer.WANInfo(), []string{cidr})), nil
	})

	return starlarkstruct.FromStringDict(starlarkstruct.Default, starlark.StringDict{
		"dns":       dnsFn,
		"tcp":       tcpFn,
		"http":      httpFn,
		"wan":       wanFn,
		"in_subnet": subnetFn,
		"members":   stringList(members),
		"fallback":  starlark.String(fallbackID),
	})
}

func stringList(items []string) *starlark.List {
	elems := make([]starlark.Value, len(items))
	for i, s := range items {
		elems[i] = starlark.String(s)
	}
	return starlark.NewList(elems)
}
