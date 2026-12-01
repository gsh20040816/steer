// SPDX-License-Identifier: GPL-3.0-or-later

// Package apply coordinates the synchronous cross-platform Apply lifecycle.
// Backends own platform resources and service operations. Callers validate
// the Intent with their platform's validation before calling Run.
package apply

import (
	"context"
	"fmt"
	"time"

	"github.com/gsh20040816/steer/go/internal/compiler"
	"github.com/gsh20040816/steer/go/internal/generation"
	model "github.com/gsh20040816/steer/go/internal/intent"
)

type Result struct {
	OK                  bool              `json:"ok"`
	Error               string            `json:"error,omitempty"`
	CandidateGeneration string            `json:"candidate_generation,omitempty"`
	Generation          string            `json:"generation,omitempty"`
	Activated           bool              `json:"activated"`
	Restarted           bool              `json:"restarted"`
	RolledBack          bool              `json:"rolled_back,omitempty"`
	IntentDigest        string            `json:"intent_digest,omitempty"`
	RuntimeDigest       string            `json:"runtime_digest,omitempty"`
	Validation          *model.Validation `json:"validation,omitempty"`
}

type Record struct {
	Sequence  string `json:"sequence"`
	Timestamp string `json:"timestamp,omitempty"`
	Result    Result `json:"result"`
}

// Backend is one platform adapter. Activate reports whether it restarted the
// service: an unchanged, healthy runtime only switches current to the
// candidate (see generation.Unchanged), everything else stops and starts.
type Backend interface {
	Prepare(context.Context, model.Intent, compiler.Output) (generation.Candidate, error)
	Activate(context.Context, generation.Candidate) (bool, error)
	Healthy(context.Context, generation.Candidate) error
	Finalize(context.Context, generation.Candidate) error
	Disable(context.Context) error
}

// RollbackBackend is an optional extension implemented by backends that retain
// a last-known-good runtime and can restore it automatically when post-activate
// health checks fail.
type RollbackBackend interface {
	Rollback(context.Context) error
}

func Run(ctx context.Context, value model.Intent, options compiler.Options, backend Backend) (Result, error) {
	compiled := compiler.Compile(value, options)
	result := Result{IntentDigest: compiled.IntentDigest, RuntimeDigest: compiled.RuntimeDigest}
	if !value.Main.Enabled {
		if err := backend.Disable(ctx); err != nil {
			return result, err
		}
		result.OK = true
		return result, nil
	}
	candidate, err := backend.Prepare(ctx, value, compiled)
	if err != nil {
		return result, err
	}
	result.CandidateGeneration = candidate.Directory
	rollback := func(cause error) (Result, error) {
		if rb, ok := backend.(RollbackBackend); ok {
			rbCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
			defer cancel()
			if rbErr := rb.Rollback(rbCtx); rbErr != nil {
				return result, fmt.Errorf("%w (rollback failed: %v)", cause, rbErr)
			}
			result.RolledBack = true
			result.Activated = false
			result.Generation = ""
		}
		return result, cause
	}
	restarted, err := backend.Activate(ctx, candidate)
	result.Restarted = restarted
	if err != nil {
		if restarted {
			return rollback(err)
		}
		return result, err
	}
	result.Generation = candidate.Directory
	result.Activated = true
	if err := backend.Healthy(ctx, candidate); err != nil {
		return rollback(err)
	}
	if err := backend.Finalize(ctx, candidate); err != nil {
		return result, err
	}
	result.OK = true
	return result, nil
}
