/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require form';
'require uci';
'require view';
'require steer as steer';
'require steer.ui-spec as uiSpec';

const dnsFields = Array.from(new Set(uiSpec.dns_protocols.flatMap((item) => item.fields)));

function dnsProtocol(value) {
	return uiSpec.dns_protocols.find((item) => item.value == value);
}

function clearUnsupportedDNSFields(sectionId, protocol) {
	if (!protocol)
		return;
	dnsFields.forEach((field) => {
		if (!protocol.fields.includes(field))
			uci.unset('steer', sectionId, field);
	});
}

function dependOnDNSField(option, field) {
	uiSpec.dns_protocols
		.filter((protocol) => protocol.fields.includes(field))
		.forEach((protocol) => option.depends('protocol', protocol.value));
	if (uiSpec.dns_protocols.some((protocol) => protocol.required_fields.includes(field)))
		option.rmempty = false;
	if (field == 'path')
		option.validate = (_sectionId, value) => steer.validateInput('dns_http_path', value);
	option.write = function(sectionId, value) {
		const protocol = dnsProtocol(uci.get('steer', sectionId, 'protocol'));
		if (!protocol?.fields.includes(field))
			return uci.unset('steer', sectionId, field);
		uci.set('steer', sectionId, field, value);
	};
}

return view.extend({
	load: function() {
		return uci.load('steer');
	},

	render: function() {
		steer.loadStyle(this);

		const m = new form.Map('steer', '');

		// 1. System & Runtime
		const main = m.section(form.NamedSection, 'main', 'steer', _('System & DNS Cache'));
		main.anonymous = true;
		main.addremove = false;

		let o = main.option(form.Value, 'default_interface', _('Default Outbound Interface'),
			_('WAN interface used for direct outbound binding and underlay loop prevention (e.g. eth1).'));
		o.placeholder = 'eth1';
		o.rmempty = true;

		o = main.option(form.DynamicList, 'infra_domain', _('Infrastructure Direct Domains'),
			_('Domains forced direct for bootstrap and subscription resolution.'));
		o.rmempty = true;

		o = main.option(form.ListValue, 'log_level', _('Log Level'));
		uiSpec.log_levels.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.default = 'warn';
		o.rmempty = false;

		o = main.option(form.Value, 'dns_cache_capacity', _('DNS Cache Capacity'));
		o.datatype = 'range(1024,10000000)';
		o.placeholder = '4096';
		o.rmempty = true;
		o.description = _('Leave empty to use default capacity.');
		o.cfgvalue = function(sectionId) {
			const value = uci.get('steer', sectionId, 'dns_cache_capacity');
			return value === '0' || value === 0 ? '' : value;
		};

		o = main.option(form.Flag, 'dns_cache_persist', _('Persist DNS Cache'));
		o.rmempty = true;

		o = main.option(form.Flag, 'dns_optimistic_cache', _('Optimistic DNS Cache'));
		o.rmempty = true;

		o = main.option(form.Value, 'probe_direct', _('Direct Probe URL'));
		o.validate = (_sectionId, value) => steer.validateInput('probe_url', value);
		o.placeholder = 'https://www.baidu.com/';
		o.rmempty = false;

		o = main.option(form.Value, 'probe_proxy', _('Proxy Probe URL'));
		o.validate = (_sectionId, value) => steer.validateInput('probe_url', value);
		o.placeholder = 'https://www.google.com/generate_204';
		o.rmempty = false;

		o = main.option(form.Value, 'speedtest_proxy', _('Proxy Speedtest URL'));
		o.validate = (_sectionId, value) => steer.validateInput('probe_url', value);
		o.placeholder = 'https://speed.cloudflare.com/__down?bytes=1000000';
		o.rmempty = false;

		// 2. Bootstrap DNS
		const boot = m.section(form.NamedSection, 'bootstrap', 'bootstrap', _('Bootstrap DNS'));
		boot.anonymous = true;
		boot.addremove = false;

		o = boot.option(form.ListValue, 'protocol', _('Protocol'));
		uiSpec.bootstrap_protocols.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.rmempty = false;

		o = boot.option(form.Value, 'server', _('Server'));
		o.datatype = 'ipaddr';
		o.rmempty = false;

		o = boot.option(form.Value, 'server_port', _('Port'));
		o.datatype = 'port';
		o.rmempty = false;

		o = boot.option(form.ListValue, 'strategy', _('Address Strategy'));
		o.value('', _('Auto (Dual-Stack)'));
		uiSpec.bootstrap_strategies.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.rmempty = true;

		// 3. DNS Profiles
		const dns = m.section(form.GridSection, 'dns_profile', _('DNS Profiles'));
		steer.configureNamedSection(dns, steer.creationDefaults('dns_profiles'));
		steer.configureOrdering(dns, 'dns_profiles');
		steer.configureRemovalGuard(dns, (sectionId) => steer.collectionReferences('dns_profiles', sectionId),
			_('DNS profile is still referenced'));
		dns.addremove = true;
		dns.nodescriptions = true;

		o = dns.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = dns.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;

		o = dns.option(form.ListValue, 'protocol', _('Protocol'));
		uiSpec.dns_protocols.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.rmempty = false;
		o.editable = true;
		o.textvalue = function(sectionId) {
			const val = uci.get('steer', sectionId, 'protocol');
			const protocol = dnsProtocol(val);
			return protocol ? steer.uiSpecLabel(protocol.label) : (val || '—');
		};
		o.write = function(sectionId, value) {
			const previous = dnsProtocol(uci.get('steer', sectionId, 'protocol'));
			const next = dnsProtocol(value);
			const currentPort = Number(uci.get('steer', sectionId, 'server_port'));
			uci.set('steer', sectionId, 'protocol', value);
			if (next && (!Number.isInteger(currentPort) || currentPort < 1 || (previous && currentPort == previous.default_port)))
				uci.set('steer', sectionId, 'server_port', String(next.default_port));
			clearUnsupportedDNSFields(sectionId, next);
		};

		o = dns.option(form.Value, 'server', _('Server'));
		o.rmempty = false;
		o.editable = true;

		o = dns.option(form.Value, 'server_port', _('Port'));
		o.datatype = 'port';
		o.rmempty = false;

		o = dns.option(form.ListValue, 'domain_strategy', _('Domain Strategy'));
		o.value('', _('Default'));
		uiSpec.bootstrap_strategies.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.rmempty = true;
		o.textvalue = function(sectionId) {
			const val = uci.get('steer', sectionId, 'domain_strategy');
			if (!val) return _('Default');
			const item = uiSpec.bootstrap_strategies.find((c) => c.value == val);
			return item ? steer.uiSpecLabel(item.label) : val;
		};

		o = dns.option(form.Value, 'tls_server_name', _('TLS server name'));
		o.modalonly = true;
		dependOnDNSField(o, 'tls_server_name');

		o = dns.option(form.Value, 'path', _('HTTP path'));
		o.placeholder = '/dns-query';
		o.modalonly = true;
		o.rmempty = true;
		o.optional = true;
		dependOnDNSField(o, 'path');

		o = dns.option(form.Flag, 'insecure', _('Skip certificate verification'));
		o.default = '0';
		o.modalonly = true;
		o.rmempty = true;
		dependOnDNSField(o, 'insecure');

		// 4. Local Proxies
		const lp = m.section(form.GridSection, 'local_proxy', _('Local Proxy Inbounds'));
		steer.configureNamedSection(lp, steer.creationDefaults('local_proxies'));
		steer.configureOrdering(lp, 'local_proxies');
		steer.configureRemovalGuard(lp, (sectionId) => steer.collectionReferences('local_proxies', sectionId),
			_('Local proxy is still referenced'));
		lp.addremove = true;
		lp.nodescriptions = true;

		o = lp.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = lp.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;

		o = lp.option(form.ListValue, 'protocol', _('Protocol'));
		uiSpec.local_proxy_protocols.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.rmempty = false;
		o.editable = true;
		o.textvalue = function(sectionId) {
			const val = uci.get('steer', sectionId, 'protocol');
			const item = uiSpec.local_proxy_protocols.find((c) => c.value == val);
			return item ? steer.uiSpecLabel(item.label) : (val || '—');
		};

		o = lp.option(form.Value, 'listen', _('Listen Address'));
		o.datatype = 'ipaddr';
		o.default = '127.0.0.1';
		o.placeholder = '127.0.0.1';
		o.rmempty = false;
		o.description = _('Addresses reachable from other devices require authentication.');

		o = lp.option(form.Value, 'listen_port', _('Listen Port'));
		o.datatype = 'port';
		o.default = '1090';
		o.rmempty = false;

		o = lp.option(form.Value, 'username', _('Username'));
		o.rmempty = true;
		o.optional = true;
		o.modalonly = true;

		o = lp.option(form.Value, 'password', _('Password'));
		o.password = true;
		o.rmempty = true;
		o.optional = true;
		o.modalonly = true;
		o.description = _('Username and password must either both be set or both be empty.');

		return m.render().then((formNode) =>
			steer.focusSection(dns, 'dns_profile')
				.then((focused) => focused || steer.focusSection(lp, 'local_proxy'))
				.then(() => {
					const mainSection = formNode?.querySelector?.('#cbi-steer-main');
					const bootSection = formNode?.querySelector?.('#cbi-steer-bootstrap');
					mainSection?.classList?.add('steer-named-grid');
					bootSection?.classList?.add('steer-named-grid', 'steer-named-grid--compact');
					if (mainSection && bootSection && mainSection.parentNode) {
						const topGrid = E('div', { 'class': 'steer-grid-2 steer-settings-top' });
						mainSection.parentNode.insertBefore(topGrid, mainSection);
						topGrid.appendChild(mainSection);
						topGrid.appendChild(bootSection);
					}
					return E('div', { 'class': 'steer-page steer-form-page' }, [
						E('div', { 'class': 'steer-header' }, [
							E('div', { 'class': 'steer-header__title' }, [
								E('span', { 'class': 'steer-header__name' }, _('Network & Settings'))
							])
						]),
						formNode
					]);
				})
		);
	},

	handleSaveApply: function(ev, mode) {
		return steer.apply(this, ev, mode);
	}
});
