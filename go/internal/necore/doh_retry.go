// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"

	boxdns "github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
)

// Use the same HTTPS authority, certificate checks and route on retry. Never
// send a private, detoured or custom resolver's questions to a public backup.
func secondaryDoH(o option.RemoteHTTPSDNSServerOptions) (option.RemoteHTTPSDNSServerOptions, bool) {
	if o.Detour != "" || (o.ServerPort != 443 && o.ServerPort != 0) || len(o.Headers) > 0 ||
		(o.Path != "" && o.Path != "/dns-query") || o.TLS == nil || !o.TLS.Enabled || o.TLS.Insecure ||
		(o.TLS.ServerName != o.Server && o.TLS.ServerName != "dns.alidns.com") {
		return o, false
	}
	switch o.Server {
	case "223.5.5.5":
		o.Server = "223.6.6.6"
	case "223.6.6.6":
		o.Server = "223.5.5.5"
	default:
		return o, false
	}
	return o, true
}

func neDNSRegistry() *boxdns.TransportRegistry {
	r := include.DNSTransportRegistry()
	registerDNSPaths(r)
	return r
}

func newResilientHTTPS(ctx context.Context, logger log.ContextLogger, tag string, o option.RemoteHTTPSDNSServerOptions) (adapter.DNSTransport, error) {
	primary, err := transport.NewHTTPS(ctx, logger, tag, o)
	if err != nil {
		return nil, err
	}
	alt, ok := secondaryDoH(o)
	if !ok {
		return primary, nil
	}
	backup, err := transport.NewHTTPS(ctx, logger, tag, alt)
	if err != nil {
		return nil, err
	}
	return &retryDoH{DNSTransport: primary, backup: backup}, nil
}

type retryDoH struct {
	adapter.DNSTransport
	backup            adapter.DNSTransport
	preferBackupUntil atomic.Int64
}

func (d *retryDoH) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	if err := d.DNSTransport.Start(stage, scope); err != nil {
		return err
	}
	return d.backup.Start(stage, scope)
}
func (d *retryDoH) Reset() {
	d.preferBackupUntil.Store(0)
	d.DNSTransport.Reset()
	d.backup.Reset()
}
func (d *retryDoH) SetKeepIdleConnections(keep bool) {
	for _, t := range []adapter.DNSTransport{d.DNSTransport, d.backup} {
		if k, ok := t.(adapter.IdleConnectionKeeper); ok {
			k.SetKeepIdleConnections(keep)
		}
	}
}
func (d *retryDoH) CloseIdleConnections() {
	for _, t := range []adapter.DNSTransport{d.DNSTransport, d.backup} {
		if k, ok := t.(adapter.IdleConnectionKeeper); ok {
			k.CloseIdleConnections()
		}
	}
}
func retryableDoH(err error) bool {
	var n net.Error
	return errors.Is(err, syscall.EADDRNOTAVAIL) || errors.Is(err, syscall.ENETUNREACH) ||
		errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ECONNREFUSED) || (errors.As(err, &n) && n.Timeout())
}

func (d *retryDoH) Exchange(ctx context.Context, q *dns.Msg) (*dns.Msg, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	useBackup := time.Now().UnixNano() < d.preferBackupUntil.Load()
	first, second := d.DNSTransport, d.backup
	if useBackup {
		first, second = second, first
	}
	// Reserve time for a second attempt, without extending the caller's deadline.
	budget := 2 * time.Second
	if deadline, ok := ctx.Deadline(); ok {
		budget = min(budget, time.Until(deadline)/2)
	}
	attempt, cancel := context.WithTimeout(ctx, budget)
	reply, err := first.Exchange(attempt, q)
	cancel()
	if err == nil || ctx.Err() != nil || !retryableDoH(err) {
		return reply, err
	}
	reply, secondErr := second.Exchange(ctx, q)
	if secondErr != nil {
		return nil, errors.Join(err, secondErr)
	}
	if useBackup {
		d.preferBackupUntil.Store(0)
	} else {
		d.preferBackupUntil.Store(time.Now().Add(30 * time.Second).UnixNano())
	}
	return reply, nil
}
func (d *retryDoH) ExchangeAsync(ctx context.Context, q *dns.Msg, callback func(*dns.Msg, error)) {
	go func() { callback(d.Exchange(ctx, q)) }()
}
