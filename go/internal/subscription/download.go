// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"errors"
	"net/http"
	"net/netip"
	"net/url"
	"strings"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

type DownloadClient func(model.Intent, model.Subscription) (*http.Client, error)

var (
	ErrDownloadRoute   = errors.New("subscription download route unavailable")
	ErrDownloadOffline = errors.New("subscription download requires an active tunnel")
)

// Use only the subscription's exact static record. Never resolve a private
// hostname using the system resolver to decide which path should be used.
func AutomaticDownloadRoute(saved model.Intent, s model.Subscription) (model.Route, error) {
	u, err := url.Parse(s.URL)
	if err != nil {
		return model.Route{}, nil
	}
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	records := s.DNSHosts[host]
	if ip, err := netip.ParseAddr(host); err == nil {
		records = []string{ip.String()}
	}
	var chosen model.Route
	for _, record := range records {
		ip, err := netip.ParseAddr(record)
		if err != nil || !ip.IsPrivate() {
			continue
		}
		for _, t := range saved.WireGuardTunnels {
			covered := false
			for _, raw := range t.AllowedPrefixes() {
				p, err := netip.ParsePrefix(raw)
				if err == nil && p.Bits() > 0 && p.Contains(ip) {
					covered = true
					break
				}
			}
			if !covered {
				continue
			}
			var matched bool
			for _, r := range saved.Routes {
				if r.Kind != "wireguard" || r.Tunnel != t.ID || !r.Enabled || !t.Enabled {
					continue
				}
				if chosen.ID != "" && chosen.Tunnel != r.Tunnel {
					return model.Route{}, ErrDownloadRoute
				}
				chosen = r
				matched = true
			}
			if !matched {
				return model.Route{}, ErrDownloadRoute
			}
		}
	}
	return chosen, nil
}

func ResolveDownloadRoute(saved model.Intent, s model.Subscription) (model.Route, error) {
	if s.DownloadRoute == "" {
		return AutomaticDownloadRoute(saved, s)
	}
	for _, r := range saved.Routes {
		if r.ID == s.DownloadRoute && r.Enabled && (r.Kind == "direct" || r.Kind == "single" || r.Kind == "wireguard") {
			return r, nil
		}
	}
	return model.Route{}, ErrDownloadRoute
}
