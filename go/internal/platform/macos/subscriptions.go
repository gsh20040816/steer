// SPDX-License-Identifier: GPL-3.0-or-later

package macos

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"os"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"github.com/gsh20040816/steer/go/internal/subscription"
)

type SubscriptionSnapshot = subscription.Snapshot
type SubscriptionStatus = subscription.Status
type SubscriptionUpdateError = subscription.UpdateError

func ReadSubscriptionStatus(configPath, stateDirectory string) ([]SubscriptionStatus, error) {
	saved, _, err := SavedStore(configPath, stateDirectory).LoadSaved()
	if err != nil {
		return nil, err
	}
	return subscription.Statuses(saved, stateDirectory), nil
}

// UpdateConfiguredSubscriptions refreshes subscription snapshots and node store
// files. For node-only subscriptions config.json and its revision are never
// changed; for policy subscriptions synced policy objects are persisted to
// configPath atomically after validation.
func UpdateConfiguredSubscriptions(ctx context.Context, client *http.Client, configPath, stateDirectory, id string) ([]SubscriptionSnapshot, error) {
	return UpdateConfiguredSubscriptionsWithGeoData(ctx, client, configPath, stateDirectory, DefaultGeoDataDirectory, id)
}

func validatorForGeoData(geoDataDirectory string) func(model.Intent) model.Validation {
	return func(v model.Intent) model.Validation {
		return ValidateWithGeoDataDirectory(v, geoDataDirectory)
	}
}

func UpdateConfiguredSubscriptionsWithGeoData(ctx context.Context, client *http.Client, configPath, stateDirectory, geoDataDirectory, id string) ([]SubscriptionSnapshot, error) {
	return UpdateSources(ctx, client, configPath, stateDirectory, geoDataDirectory, id, nil, nil)
}

func UpdateSources(ctx context.Context, client *http.Client, configPath, stateDirectory, geoDataDirectory, id string, download subscription.DownloadClient, local *subscription.LocalSource) ([]SubscriptionSnapshot, error) {
	store := SavedStore(configPath, stateDirectory)
	saved, expectedRevision, err := store.LoadSaved()
	if err != nil {
		return nil, err
	}
	normalizedGeo := normalizeGeoDataDirectory(geoDataDirectory)
	return subscription.UpdateWithOptions(ctx, client, saved, store.nodes(), stateDirectory, id, validatorForGeoData(normalizedGeo), subscription.UpdateOptions{
		DownloadClient:    download,
		LocalSource:       local,
		ExclusivePolicy:   true,
		AllowWireGuard:    true,
		AllowDNSHosts:     true,
		FollowBusinessDNS: true,
		AvailableGeo:      subscription.AvailableGeoFromDirectory(normalizedGeo),
		SaveConfig: func(cfg model.Intent) error {
			_, currentRevision, loadErr := store.Load()
			if loadErr != nil {
				return loadErr
			}
			if currentRevision != expectedRevision {
				return ErrRevisionConflict
			}
			var encoded bytes.Buffer
			if err := model.EncodeJSON(&encoded, cfg); err != nil {
				return err
			}
			if err := atomicWrite(configPath, encoded.Bytes()); err != nil {
				return fmt.Errorf("write macOS canonical intent: %w", err)
			}
			return nil
		},
	})
}

func CleanSubscriptionNode(configPath, stateDirectory, id, nodeID string) error {
	return CleanSubscriptionNodeWithGeoData(configPath, stateDirectory, DefaultGeoDataDirectory, id, nodeID)
}

func CleanSubscriptionNodeWithGeoData(configPath, stateDirectory, geoDataDirectory, id, nodeID string) error {
	store := SavedStore(configPath, stateDirectory)
	saved, _, err := store.LoadSaved()
	if err != nil {
		return err
	}
	return subscription.CleanStale(saved, store.nodes(), id, nodeID, validatorForGeoData(geoDataDirectory))
}

func SetSubscriptionNodeEnabled(configPath, stateDirectory, id, nodeID string, enabled bool) error {
	return SetSubscriptionNodeEnabledWithGeoData(configPath, stateDirectory, DefaultGeoDataDirectory, id, nodeID, enabled)
}

func SetSubscriptionNodeEnabledWithGeoData(configPath, stateDirectory, geoDataDirectory, id, nodeID string, enabled bool) error {
	store := SavedStore(configPath, stateDirectory)
	saved, _, err := store.LoadSaved()
	if err != nil {
		return err
	}
	return subscription.SetNodeEnabled(saved, store.nodes(), id, nodeID, enabled, validatorForGeoData(geoDataDirectory))
}

func ListSubscriptionNodes(configPath, stateDirectory, id string) (subscription.NodeList, error) {
	saved, _, err := SavedStore(configPath, stateDirectory).LoadSaved()
	if err != nil {
		return subscription.NodeList{}, err
	}
	return subscription.ListNodes(saved, id)
}

// RemoveOrphanNodes drops store files of subscriptions that are no longer in
// the configuration. It runs after a successful save or Apply.
func RemoveOrphanNodes(configPath, stateDirectory string) error {
	store := SavedStore(configPath, stateDirectory)
	config, _, err := store.Load()
	if err != nil {
		return err
	}
	return store.RemoveOrphanNodes(config)
}

// NeedsMigration reports whether the configuration is still schema 9.
func NeedsMigration(configPath string) bool {
	content, err := os.ReadFile(configPath)
	return err == nil && subscription.LegacyJSON(content)
}

// Migrate moves the subscription nodes of a schema 9 config.json into the
// node store and sets schema 10. It is idempotent: every other schema is left
// untouched and reported by validation instead. The caller restores the
// configuration's admin-group permissions.
func Migrate(configPath, stateDirectory string) (bool, error) {
	store := SavedStore(configPath, stateDirectory)
	content, err := os.ReadFile(configPath)
	if err != nil {
		return false, fmt.Errorf("read macOS canonical intent for migration: %w", err)
	}
	if !subscription.LegacyJSON(content) {
		return false, nil
	}
	config, err := model.DecodeJSON(bytes.NewReader(content))
	if err != nil {
		return false, err
	}
	migration := subscription.PlanMigration(config)
	if err := subscription.WriteMigratedNodes(migration, store.nodes(), stateDirectory); err != nil {
		return false, err
	}
	var encoded bytes.Buffer
	if err := model.EncodeJSON(&encoded, migration.Config); err != nil {
		return false, err
	}
	if err := atomicWrite(configPath, encoded.Bytes()); err != nil {
		return false, fmt.Errorf("write migrated macOS canonical intent: %w", err)
	}
	return true, nil
}
