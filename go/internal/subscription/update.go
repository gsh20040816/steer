// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"time"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

// Snapshot is the persistent fetch status of one subscription. It never holds
// nodes: they live only in the node store, so credentials are not copied.
type Snapshot struct {
	SubscriptionID string          `json:"subscription_id"`
	URL            string          `json:"url"`
	FetchedAt      time.Time       `json:"fetched_at"`
	Skipped        int             `json:"skipped"`
	SkippedReasons []SkippedReason `json:"skipped_reasons,omitempty"`
	Added          int             `json:"added,omitempty"`
	LastFailure    *Failure        `json:"last_failure,omitempty"`
}

// AutomaticUpdateDue applies the shared scheduling semantics used by every
// platform dispatcher. An empty interval is manual-only, while a configured
// interval is due on the first fetch and at the exact interval boundary.
func AutomaticUpdateDue(updateInterval string, fetchedAt, now time.Time) (bool, error) {
	if updateInterval == "" {
		return false, nil
	}
	interval, err := time.ParseDuration(updateInterval)
	if err != nil {
		return false, err
	}
	if interval <= 0 {
		return false, fmt.Errorf("duration must be positive")
	}
	return fetchedAt.IsZero() || !now.Before(fetchedAt.Add(interval)), nil
}

const maxSubscriptionBytes = 16 << 20

// LocalSource is supplied by the app for one explicit refresh. Never open
// a path from the saved document or fall back to a network request.
type LocalSource struct {
	URL      string
	Document string
}

func readSource(ctx context.Context, client *http.Client, saved model.Intent, configured model.Subscription, opts UpdateOptions) (string, error) {
	if local := opts.LocalSource; local != nil || configured.IsLocalSource() {
		if local == nil || !configured.IsLocalSource() || local.URL != configured.URL {
			return "", fmt.Errorf("file source unavailable or changed")
		}
		if len(local.Document) > maxSubscriptionBytes {
			return "", fmt.Errorf("subscription exceeds the 16 MiB size limit")
		}
		return local.Document, nil
	}
	if opts.DownloadClient != nil {
		var err error
		client, err = opts.DownloadClient(saved, configured)
		if err != nil {
			return "", err
		}
	} else if configured.DownloadRoute != "" {
		return "", ErrDownloadRoute
	}
	body, err := FetchRaw(ctx, client, configured)
	return string(body), err
}

func FetchRaw(ctx context.Context, client *http.Client, configured model.Subscription) ([]byte, error) {
	parsedURL, parseErr := url.Parse(configured.URL)
	if parseErr != nil || (!strings.EqualFold(parsedURL.Scheme, "http") && !strings.EqualFold(parsedURL.Scheme, "https")) || parsedURL.Host == "" {
		return nil, fmt.Errorf("subscription URL must be an absolute HTTP or HTTPS URL")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, configured.URL, nil)
	if err != nil {
		return nil, fmt.Errorf("create subscription request: %w", err)
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, fmt.Errorf("download subscription: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return nil, fmt.Errorf("subscription returned HTTP %d", response.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, maxSubscriptionBytes+1))
	if err != nil {
		return nil, fmt.Errorf("read subscription: %w", err)
	}
	if len(body) > maxSubscriptionBytes {
		return nil, fmt.Errorf("subscription exceeds the 16 MiB size limit")
	}
	return body, nil
}

func Fetch(ctx context.Context, client *http.Client, configured model.Subscription) (ParseResult, error) {
	body, err := FetchRaw(ctx, client, configured)
	if err != nil {
		return ParseResult{}, err
	}
	return parseFetchedNodes(string(body))
}

func parseFetchedNodes(body string) (ParseResult, error) {
	parsed := ParseList(body)
	if len(parsed.Nodes) == 0 {
		return ParseResult{}, fmt.Errorf("subscription contains no valid nodes")
	}
	return parsed, nil
}

// Update refreshes the enabled subscriptions of the complete Saved Intent that
// are due, or only the named one. Nodes are merged with the stored nodes (route
// references come from the Saved configuration) and the complete Intent with
// every merged subscription must pass the platform validation. Only the node
// store and status snapshots are written: the Saved configuration is never
// written and nothing is applied. One failing subscription does not hold back
// the others; their failures are joined into the returned error.
func Update(ctx context.Context, client *http.Client, saved model.Intent, store NodeStore, stateDirectory, id string, validate func(model.Intent) model.Validation) ([]Snapshot, error) {
	return UpdateWithOptions(ctx, client, saved, store, stateDirectory, id, validate, UpdateOptions{})
}

// UpdateWithOptions refreshes node-only and full policy subscriptions. For
// mode=="" or mode=="nodes" subscriptions, opts.SaveConfig is never called and
// the Saved configuration file remains untouched. For mode=="policy"
// subscriptions, synced routes, remote rule-sets, DNS profiles, WireGuard
// tunnels (when AllowWireGuard is true), and rules are validated atomically and
// persisted through opts.SaveConfig.
func UpdateWithOptions(
	ctx context.Context,
	client *http.Client,
	saved model.Intent,
	store NodeStore,
	stateDirectory, id string,
	validate func(model.Intent) model.Validation,
	opts UpdateOptions,
) ([]Snapshot, error) {
	if opts.ExclusivePolicy && !saved.HasSingleRuleSource() {
		return nil, fmt.Errorf("multiple subscriptions selected for rule updates")
	}
	if opts.LocalSource != nil && id == "" {
		return nil, fmt.Errorf("file refresh requires a source ID")
	}
	scheduleTime := time.Now()
	var result []Snapshot
	var failures []error
	merged := map[string][]model.Node{}
	candidate := saved
	policyChanged := false
	sources := saved.Subscriptions
	if opts.ExclusivePolicy {
		// A rules-only feed may refer to a node arriving in the same batch.
		sources = append([]model.Subscription(nil), sources...)
		sort.SliceStable(sources, func(i, j int) bool { return !sources[i].AppliesRules() && sources[j].AppliesRules() })
	}
	for _, configured := range sources {
		if !configured.SyncEnabled() || (id != "" && configured.ID != id) {
			continue
		}
		var previous *Snapshot
		if snapshot, err := ReadSnapshot(stateDirectory, configured.ID); err == nil {
			previous = &snapshot
		}
		if id == "" {
			var fetchedAt time.Time
			if previous != nil {
				fetchedAt = previous.FetchedAt
			}
			due, err := AutomaticUpdateDue(configured.UpdateInterval, fetchedAt, scheduleTime)
			if err != nil {
				return nil, fmt.Errorf("subscription %s has invalid update interval: %w", configured.ID, err)
			}
			if !due {
				continue
			}
		}

		body, fetchErr := readSource(ctx, client, saved, configured, opts)
		if fetchErr != nil {
			if saveErr := SaveSnapshot(stateDirectory, FailedSnapshot(configured, previous, fetchErr, time.Now())); saveErr != nil {
				fetchErr = saveErr
			}
			failures = append(failures, NewUpdateError(configured.ID, fetchErr))
			continue
		}
		old := SubscriptionNodes(saved, configured.ID)
		if configured.AppliesRules() {
			synced, syncErr := applyPolicySubscription(candidate, configured, body, old, opts)
			if syncErr != nil {
				if saveErr := SaveSnapshot(stateDirectory, FailedSnapshot(configured, previous, syncErr, time.Now())); saveErr != nil {
					syncErr = saveErr
				}
				failures = append(failures, NewUpdateError(configured.ID, syncErr))
				continue
			}
			candidate = synced.Candidate
			if configured.AppliesNodes() {
				merged[configured.ID] = synced.MergedNodes
			}
			policyChanged = true
			result = append(result, SuccessfulSnapshot(configured, previous, old, synced.MergedNodes, synced.ParseResult, time.Now()))
			continue
		}

		fetched, err := parseFetchedNodes(body)
		if err != nil {
			if saveErr := SaveSnapshot(stateDirectory, FailedSnapshot(configured, previous, err, time.Now())); saveErr != nil {
				err = saveErr
			}
			failures = append(failures, NewUpdateError(configured.ID, err))
			continue
		}
		merged[configured.ID] = Merge(configured.ID, old, fetched.Nodes, candidate.Routes)
		candidate.Nodes = Replace(candidate.Nodes, configured.ID, merged[configured.ID])
		result = append(result, SuccessfulSnapshot(configured, previous, old, merged[configured.ID], fetched, time.Now()))
	}
	if id != "" && len(result) == 0 && len(failures) == 0 {
		return nil, fmt.Errorf("enabled subscription %q was not found", id)
	}
	if len(result) > 0 {
		if validation := validate(candidate); !validation.OK {
			issue := validation.Errors[0]
			return nil, fmt.Errorf("subscription update produced invalid candidate: %s %q option %q: %s", issue.ObjectType, issue.ObjectID, issue.Option, issue.Message)
		}
		type nodeStoreBackup struct {
			id      string
			existed bool
			content []byte
		}
		backups := make([]nodeStoreBackup, 0, len(result))
		for _, snapshot := range result {
			if _, write := merged[snapshot.SubscriptionID]; !write {
				continue
			}
			p := store.Path(snapshot.SubscriptionID)
			raw, readErr := os.ReadFile(p)
			if readErr == nil {
				backups = append(backups, nodeStoreBackup{id: snapshot.SubscriptionID, existed: true, content: raw})
			} else if os.IsNotExist(readErr) {
				backups = append(backups, nodeStoreBackup{id: snapshot.SubscriptionID, existed: false})
			} else if store.Directory != "" {
				return nil, fmt.Errorf("read existing subscription nodes %q: %w", snapshot.SubscriptionID, readErr)
			}
		}
		rollbackNodeStore := func(limit int) {
			if store.Directory == "" {
				return
			}
			for i := 0; i < limit && i < len(backups); i++ {
				b := backups[i]
				p := store.Path(b.id)
				if b.existed {
					_ = writeFileAtomic(p, b.content)
				} else {
					_ = os.Remove(p)
				}
			}
		}
		for i, backup := range backups {
			if err := store.Save(backup.id, merged[backup.id]); err != nil {
				rollbackNodeStore(i)
				return nil, err
			}
		}
		if policyChanged && opts.SaveConfig != nil {
			if err := opts.SaveConfig(StripSubscriptionNodes(candidate)); err != nil {
				rollbackNodeStore(len(backups))
				return nil, err
			}
		}
		for _, snapshot := range result {
			if err := SaveSnapshot(stateDirectory, snapshot); err != nil {
				return nil, err
			}
		}
	}
	// Orphans are harmless (never attached); a failed removal is retried by
	// the next update, save or Apply.
	_ = store.RemoveOrphans(saved.Subscriptions)
	return result, errors.Join(failures...)
}

func Merge(subscriptionID string, old, fresh []model.Node, routes []model.Route) []model.Node {
	oldByFingerprint := make(map[string]model.Node, len(old))
	for _, node := range old {
		oldByFingerprint[Fingerprint(node)] = node
	}
	referencedNodeIDs := make(map[string]bool, len(routes))
	for _, route := range routes {
		for _, nodeID := range route.PrimaryNodes() {
			if nodeID != "" {
				referencedNodeIDs[nodeID] = true
			}
		}
		for _, nodeID := range route.UDPNodePool() {
			if nodeID != "" {
				referencedNodeIDs[nodeID] = true
			}
		}
	}
	seen := make(map[string]bool, len(fresh))
	merged := make([]model.Node, 0, len(old)+len(fresh))
	for _, node := range fresh {
		fingerprint := Fingerprint(node)
		if seen[fingerprint] {
			continue
		}
		previous, exists := oldByFingerprint[fingerprint]
		enabled := true
		if exists {
			node.ID = previous.ID
			enabled = previous.Enabled
		}
		if node.ID == "" {
			node.ID = stableNodeID(subscriptionID, fingerprint)
		}
		node.Enabled, node.SourceSubscription, node.SourceFingerprint, node.PinnedStale = enabled, subscriptionID, fingerprint, false
		merged = append(merged, node)
		seen[fingerprint] = true
	}
	for _, node := range old {
		fingerprint := Fingerprint(node)
		if seen[fingerprint] || !referencedNodeIDs[node.ID] {
			continue
		}
		node.SourceSubscription, node.SourceFingerprint, node.PinnedStale = subscriptionID, fingerprint, true
		merged = append(merged, node)
	}
	sort.SliceStable(merged, func(left, right int) bool { return merged[left].ID < merged[right].ID })
	return merged
}

func Replace(existing []model.Node, subscriptionID string, replacement []model.Node) []model.Node {
	result := make([]model.Node, 0, len(existing)+len(replacement))
	for _, node := range existing {
		if node.SourceSubscription != subscriptionID {
			result = append(result, node)
		}
	}
	return append(result, replacement...)
}

func stableNodeID(subscriptionID, fingerprint string) string {
	prefix := subscriptionID
	if len(prefix) > 19 {
		prefix = prefix[:19]
	}
	return prefix + "_" + fingerprint[:12]
}
