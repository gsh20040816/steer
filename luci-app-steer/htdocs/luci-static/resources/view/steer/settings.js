/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require form';
'require uci';
'require view';
'require steer as steer';

return view.extend({
	load: function() {
		return uci.load('steer');
	},

	render: function() {
		steer.loadStyle(this);

		const m = new form.Map('steer', _('Network & Settings'),
			_('Configure Bootstrap DNS, DNS Profiles, Local Proxies, and system runtime parameters.'));

		// 1. System & Runtime (main section)
		const main = m.section(form.NamedSection, 'main', 'steer', _('System & DNS Cache'));
		main.anonymous = true;
		main.addremove = false;

		let o = main.option(form.Value, 'default_interface', _('Default Outbound Interface'),
			_('WAN interface used for direct outbound binding and underlay loop prevention (e.g. eth1).'));
		o.placeholder = 'eth1';
		o.rmempty = true;

		o = main.option(form.DynamicList, 'infra_domains', _('Infrastructure Direct Domains'),
			_('Domains forced direct for bootstrap and subscription resolution.'));
		o.rmempty = true;

		o = main.option(form.ListValue, 'log_level', _('Log Level'));
		o.value('error', 'error');
		o.value('warn', 'warn');
		o.value('info', 'info');
		o.value('debug', 'debug');
		o.default = 'info';

		o = main.option(form.Flag, 'dns_cache_persist', _('Persist DNS Cache'));
		o.rmempty = true;

		o = main.option(form.Flag, 'dns_optimistic_cache', _('Optimistic DNS Cache'));
		o.rmempty = true;

		o = main.option(form.Value, 'probe_direct', _('Direct Probe URL'));
		o.rmempty = true;

		o = main.option(form.Value, 'probe_proxy', _('Proxy Probe URL'));
		o.rmempty = true;

		// 2. Bootstrap DNS
		const boot = m.section(form.NamedSection, 'bootstrap', 'bootstrap', _('Bootstrap DNS'));
		boot.anonymous = true;
		boot.addremove = false;

		o = boot.option(form.ListValue, 'protocol', _('Protocol'));
		o.value('udp', 'UDP');
		o.value('tcp', 'TCP');
		o.value('https', 'DoH (HTTPS)');
		o.value('tls', 'DoT (TLS)');

		o = boot.option(form.Value, 'server', _('Server'));
		o = boot.option(form.Value, 'server_port', _('Port'));
		o.datatype = 'port';
		o = boot.option(form.ListValue, 'strategy', _('Address Strategy'));
		o.value('', _('Auto (Dual-Stack)'));
		o.value('prefer_ipv4', _('Prefer IPv4'));
		o.value('prefer_ipv6', _('Prefer IPv6'));
		o.value('ipv4_only', _('IPv4 Only'));
		o.rmempty = true;

		// 3. DNS Profiles
		const dns = m.section(form.GridSection, 'dns_profile', _('DNS Profiles'));
		dns.addremove = true;
		dns.anonymous = false;
		dns.nodescriptions = true;

		o = dns.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o = dns.option(form.Value, 'name', _('Name'));
		o = dns.option(form.ListValue, 'protocol', _('Protocol'));
		o.value('https', 'DoH');
		o.value('tls', 'DoT');
		o.value('udp', 'UDP');
		o.value('tcp', 'TCP');
		o = dns.option(form.Value, 'server', _('Server'));
		o = dns.option(form.Value, 'server_port', _('Port'));
		o.datatype = 'port';
		o = dns.option(form.ListValue, 'domain_strategy', _('Domain Strategy'));
		o.value('', _('Default'));
		o.value('prefer_ipv4', _('Prefer IPv4'));
		o.value('prefer_ipv6', _('Prefer IPv6'));
		o.value('ipv4_only', _('IPv4 Only'));
		o.rmempty = true;

		// 4. Local Proxies
		const lp = m.section(form.GridSection, 'local_proxy', _('Local Proxy Inbounds'));
		lp.addremove = true;
		lp.anonymous = false;
		lp.nodescriptions = true;

		o = lp.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o = lp.option(form.Value, 'name', _('Name'));
		o = lp.option(form.ListValue, 'protocol', _('Protocol'));
		o.value('mixed', 'Mixed (HTTP + SOCKS5)');
		o.value('http', 'HTTP');
		o.value('socks', 'SOCKS5');
		o = lp.option(form.Value, 'listen', _('Listen Address'));
		o.default = '127.0.0.1';
		o = lp.option(form.Value, 'listen_port', _('Listen Port'));
		o.datatype = 'port';

		return m.render();
	}
});
