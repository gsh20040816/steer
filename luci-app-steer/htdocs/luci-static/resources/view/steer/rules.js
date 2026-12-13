/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

'use strict';
'require form';
'require uci';
'require view';
'require steer as steer';
'require steer.ui-spec as uiSpec';

function asList(value) {
	if (value == null)
		return [];
	return Array.isArray(value) ? value : [ value ];
}

function collectReferences(objects, rules, field, label, nodeNames, missingLabel) {
	const known = {};
	const references = [];
	objects.forEach((object) => {
		known[object['.name']] = true;
		const primaryNodes = asList(object.nodes).length ? asList(object.nodes) : (object.node ? [ object.node ] : []);
		const nodeDisplay = primaryNodes.length
			? (nodeNames?.[primaryNodes[0]] || _('Missing node')) + (primaryNodes.length > 1 ? ' +%d'.format(primaryNodes.length - 1) : '')
			: _('not selected');
		const detail = object.server && object.server_port ? '%s:%s'.format(object.server, object.server_port)
			: (object.listen && object.listen_port ? '%s:%s'.format(object.listen, object.listen_port)
				: (object.kind == 'single' ? _('Node: %s').format(nodeDisplay) : ''));
		references.push({ id: object['.name'], label: label ? label(object) : (object.name || _('Unnamed')), detail });
	});
	rules.forEach((rule) => {
		asList(rule[field]).forEach((value) => {
			if (value && !known[value]) {
				known[value] = true;
				references.push({ id: value, label: missingLabel || _('Missing reference') });
			}
		});
	});
	return steer.disambiguateReferences(references).map((reference) => [ reference.id, reference.label ]);
}

function routeReferenceLabel(route) {
	if (route.name)
		return route.name;
	switch (route.kind) {
	case 'direct': return _('Direct');
	case 'block': return _('Reject');
	default: return _('Unnamed');
	}
}

function addReferences(option, references) {
	references.forEach((reference) => option.value(reference[0], reference[1]));
}

function editorLines(value) {
	return String(value || '').split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
}

function currentLine(value, cursor) {
	const text = String(value || '');
	const position = Math.max(0, Math.min(cursor == null ? text.length : cursor, text.length));
	const start = text.lastIndexOf('\n', position - 1) + 1;
	const next = text.indexOf('\n', position);
	const end = next < 0 ? text.length : next;
	return { start, end, value: text.slice(start, end).trim() };
}

function editorSuggestions(kind, value, catalog) {
	const query = String(value || '').trim().toLowerCase();
	const prefixes = kind == 'domain' ? uiSpec.domain_prefixes : uiSpec.ip_prefixes;
	const geoPrefix = kind == 'domain' ? 'geosite:' : 'geoip:';
	if (query.startsWith(geoPrefix)) {
		const needle = query.slice(geoPrefix.length);
		return (catalog || []).filter((name) =>
			String(name).toLowerCase().includes(needle)).map((name) => geoPrefix + name);
	}
	if (query == '' || prefixes.some((prefix) => prefix.startsWith(query)))
		return prefixes.filter((prefix) => prefix.startsWith(query));
	return [];
}

function acceptsSuggestion(key) {
	return key == 'Tab';
}

const MatchEditor = form.TextValue.extend({
	__name__: 'Steer.MatchEditor',
	currentLine: currentLine,
	editorSuggestions: editorSuggestions,
	acceptsSuggestion: acceptsSuggestion,

	cfgvalue: function(sectionId) {
		return asList(uci.get('steer', sectionId, this.option)).join('\n');
	},

	write: function(sectionId, value) {
		const lines = editorLines(value);
		if (lines.length)
			uci.set('steer', sectionId, this.option, lines);
		else
			uci.unset('steer', sectionId, this.option);
	},

	remove: function(sectionId) {
		uci.unset('steer', sectionId, this.option);
	},

	renderWidget: function() {
		const widget = form.TextValue.prototype.renderWidget.apply(this, arguments);
		const textarea = widget.matches?.('textarea') ? widget : widget.querySelector('textarea');
		if (!textarea)
			return widget;
		textarea.classList.add('steer-match-editor__input');
		textarea.setAttribute('autocomplete', 'off');
		textarea.setAttribute('autocapitalize', 'off');
		textarea.setAttribute('spellcheck', 'false');

		const list = E('div', {
			'class': 'steer-match-editor__suggestions',
			'role': 'listbox',
			'hidden': ''
		});
		const status = E('div', { 'class': 'steer-match-editor__status' });
		let matches = [];
		let active = 0;

		const select = (value) => {
			const line = currentLine(textarea.value, textarea.selectionStart);
			textarea.value = textarea.value.slice(0, line.start) + value + textarea.value.slice(line.end);
			const position = line.start + value.length;
			textarea.setSelectionRange(position, position);
			textarea.dispatchEvent(new Event('input', { bubbles: true }));
			textarea.focus();
		};

		const renderSuggestions = () => {
			const line = currentLine(textarea.value, textarea.selectionStart);
			matches = editorSuggestions(this.matchKind, line.value, this.catalogNames);
			active = Math.min(active, Math.max(0, matches.length - 1));
			list.replaceChildren();
			if (!matches.length) {
				list.hidden = true;
				status.textContent = '';
				return;
			}
			const visible = matches.slice(0, 50);
			visible.forEach((value, index) => {
				const button = E('button', {
					'type': 'button',
					'class': 'steer-match-editor__suggestion' + (index == active ? ' is-active' : ''),
					'role': 'option',
					'aria-selected': index == active ? 'true' : 'false'
				}, value);
				button.addEventListener('mousedown', (event) => event.preventDefault());
				button.addEventListener('click', () => select(value));
				list.appendChild(button);
			});
			status.textContent = matches.length > visible.length ?
				_('%d matches; showing the first %d.').format(matches.length, visible.length) :
				_('%d matches.').format(matches.length);
			list.hidden = false;
		};

		const resetSuggestions = () => {
			active = 0;
			renderSuggestions();
		};
		textarea.addEventListener('input', resetSuggestions);
		textarea.addEventListener('click', resetSuggestions);
		textarea.addEventListener('focus', resetSuggestions);
		textarea.addEventListener('keydown', (event) => {
			if (list.hidden || !matches.length)
				return;
			if (event.key == 'ArrowDown' || event.key == 'ArrowUp') {
				const direction = event.key == 'ArrowDown' ? 1 : -1;
				active = (active + direction + Math.min(matches.length, 50)) % Math.min(matches.length, 50);
				renderSuggestions();
				event.preventDefault();
			}
			else if (acceptsSuggestion(event.key)) {
				select(matches[active]);
				event.preventDefault();
			}
			else if (event.key == 'Escape') {
				list.hidden = true;
				status.textContent = '';
				event.preventDefault();
			}
		});

		return E('div', { 'class': 'steer-match-editor' }, [ widget, list, status ]);
	}
});

function configureMatchEditor(option, catalog, kind) {
	const geoKind = kind == 'domain' ? 'geosite' : 'geoip';
	const source = catalog?.[geoKind] || {};
	const names = Array.isArray(source.names) ? source.names : [];
	option.matchKind = kind;
	option.catalogNames = names;
	option.currentLine = currentLine;
	option.editorSuggestions = editorSuggestions;
	option.editorLines = editorLines;
	option.acceptsSuggestion = acceptsSuggestion;
	option.rows = 7;
	option.description = source.ok === true ?
		_('%d valid %s names are available for dynamic completion.').format(names.length, geoKind) :
		_('The valid-name catalog is unavailable: %s').format(steer.rpcErrorText(source));
}

function validatePortRange(_sectionId, value) {
	if (!value) return true;
	const match = /^(\d+):(\d+)$/.exec(String(value).trim());
	if (!match) return _('Enter a port range in start:end format (1..65535).');
	const first = Number(match[1]);
	const last = Number(match[2]);
	return (first >= 1 && last <= 65535 && first <= last)
		? true
		: _('Enter a port range in start:end format (1..65535).');
}

function matchSummaryTokens(sectionId) {
	if (uci.get('steer', sectionId, 'default') == '1')
		return [ 'default' ];
	return uiSpec.rule_match_fields.flatMap((field) => {
		const values = asList(uci.get('steer', sectionId, field));
		if (!values.length) return [];
		return [ (field == 'network' || field == 'protocol')
			? '%s:%s'.format(field, values.join('/'))
			: '%s:%d'.format(field, values.length) ];
	});
}

function matchDNSContinues(sectionId) {
	const populated = uiSpec.rule_match_fields.filter((field) => asList(uci.get('steer', sectionId, field)).length > 0);
	return !populated.includes('domain_match') && !populated.includes('rule_set') &&
		populated.some((field) => uiSpec.rule_connection_only_fields.includes(field));
}

function matchSummary(sectionId) {
	let parts = [];
	const inbounds = asList(uci.get('steer', sectionId, 'inbound'));
	const ruleSets = asList(uci.get('steer', sectionId, 'rule_set')).length;
	const domains = asList(uci.get('steer', sectionId, 'domain_match')).length;
	const clients = asList(uci.get('steer', sectionId, 'source_ip_cidr')).length;
	const macs = asList(uci.get('steer', sectionId, 'source_mac_address')).length;
	const addresses = asList(uci.get('steer', sectionId, 'ip_match')).length;
	const networks = asList(uci.get('steer', sectionId, 'network'));
	const protocols = asList(uci.get('steer', sectionId, 'protocol'));
	const ports = asList(uci.get('steer', sectionId, 'port')).length;
	const portRanges = asList(uci.get('steer', sectionId, 'port_range')).length;
	if (inbounds.length)
		parts.push(_('%d inbounds').format(inbounds.length));
	if (ruleSets)
		parts.push(_('%d remote rule-sets').format(ruleSets));
	if (domains)
		parts.push(_('%d domain patterns').format(domains));
	if (clients)
		parts.push(_('%d client ranges').format(clients));
	if (macs)
		parts.push(_('%d client MAC addresses').format(macs));
	if (addresses)
		parts.push(_('%d destination IP expressions').format(addresses));
	if (networks.length)
		parts.push(networks.join('/').toUpperCase());
	if (protocols.length)
		parts.push(_('Protocols: %s').format(protocols.join('/').toUpperCase()));
	if (ports)
		parts.push(_('%d ports').format(ports));
	if (portRanges)
		parts.push(_('%d port ranges').format(portRanges));
	if (matchDNSContinues(sectionId))
		parts.push(_('DNS continues to the next rule'));
	return parts.length ? parts.join(', ') : _('No match condition');
}

return view.extend({
	load: function() {
		return Promise.all([ uci.load('steer'), steer.geodataCatalog(), steer.subscriptionNodes() ]);
	},

	render: function(data) {
		let m, s, o;
		const catalog = data[1] || {};
		const subNodesResp = data[2] || {};
		steer.loadStyle(this);
		const rules = uci.sections('steer', 'rule');
		const dnsProfiles = uci.sections('steer', 'dns_profile');
		const routes = uci.sections('steer', 'route');
		const localProxies = uci.sections('steer', 'local_proxy');
		const ruleSets = uci.sections('steer', 'rule_set');
		const nodeNames = {};
		(uci.sections('steer', 'node') || []).forEach((n) => { nodeNames[n['.name']] = n.name || _('Unnamed'); });
		(subNodesResp?.subscriptions || []).forEach((sub) => {
			(sub.nodes || []).forEach((n) => {
				if (n.id) nodeNames[n.id] = n.name || _('Unnamed');
			});
		});
		const defaultRule = rules.find((rule) => rule.default == '1');
		const dnsReferences = collectReferences(dnsProfiles, rules, 'dns_profile', null, nodeNames, _('Missing DNS profile'));
		const routeReferences = collectReferences(routes, rules, 'route', routeReferenceLabel, nodeNames, _('Missing route'));
		const inboundReferences = collectReferences(localProxies, rules, 'inbound', null, nodeNames, _('Missing local proxy'));
		const ruleSetReferences = collectReferences(ruleSets, rules, 'rule_set', null, nodeNames, _('Missing remote rule-set'));
		const ruleSetDetourReferences = collectReferences(
			routes.filter((r) => r.kind != 'block'),
			ruleSets,
			'detour',
			routeReferenceLabel,
			nodeNames,
			_('Missing route')
		);

		m = new form.Map('steer', '');

		const bypass = m.section(form.NamedSection, 'main', 'steer', _('Kernel 0x2024 Bypass'),
			_('Matching traffic bypasses sing-box directly in nftables.'));
		bypass.anonymous = true;
		bypass.addremove = false;
		o = bypass.option(form.Flag, 'bypass_geoip_cn', _('GeoIP CN Kernel Bypass'));
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'bypass_iface', _('Bypass Interfaces'));
		o.placeholder = 'br-qb';
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'bypass_source_cidr', _('Bypass Source CIDRs'));
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'bypass_dest_cidr', _('Bypass Destination CIDRs'));
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'bypass_ipv6_suffix', _('IPv6 Suffixes'));
		o.placeholder = '::42:acff:fe11:10';
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'bypass_port', _('Bypass Ports'));
		o.datatype = 'port';
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'bypass_port_range', _('Bypass Port Ranges'));
		o.placeholder = '30000:31000';
		o.validate = validatePortRange;
		o.rmempty = true;
		o = bypass.option(form.DynamicList, 'proxy_override_ip', _('Proxy Override IPs'));
		o.rmempty = true;

		const rsSec = m.section(form.GridSection, 'rule_set', _('Remote Rule-Sets'),
			_('Subscribe to remote sing-box rule-set URLs (.srs binary or .json source) for reuse across steering rules.'));
		steer.configureNamedSection(rsSec, steer.creationDefaults('rule_sets'));
		steer.configureOrdering(rsSec, 'rule_sets');
		steer.configureRemovalGuard(rsSec, (sectionId) => steer.collectionReferences('rule_sets', sectionId),
			_('Remote rule-set is still referenced'));
		rsSec.addremove = true;
		rsSec.nodescriptions = true;
		rsSec.addbtntitle = _('Add remote rule-set');

		o = rsSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;

		o = rsSec.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;

		o = rsSec.option(form.ListValue, 'format', _('Rule-set format'));
		(uiSpec.rule_set_formats || []).forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.default = 'binary';
		o.rmempty = false;

		o = rsSec.option(form.Value, 'url', _('Rule-set URL'));
		o.rmempty = false;
		o.placeholder = 'https://example.com/rules.srs';
		o.validate = (_sectionId, value) => steer.validateInput('ruleset_url', value);
		o.textvalue = function(sid) {
			const raw = uci.get('steer', sid, 'url') || '';
			try {
				const parsed = new URL(raw);
				return parsed.host + parsed.pathname;
			}
			catch (_) { return raw; }
		};

		o = rsSec.option(form.ListValue, 'detour', _('Detour Route'));
		o.value('', _('Direct'));
		addReferences(o, ruleSetDetourReferences);
		o.rmempty = true;

		o = rsSec.option(form.Value, 'update_interval', _('Update Interval'));
		o.default = '24h';
		o.placeholder = '24h';
		o.validate = (_sectionId, value) => steer.validateInput('positive_duration', value);
		o.rmempty = true;

		s = m.section(form.GridSection, 'rule', _('Ordered steering rules'));
		const directRoute = routes.find((route) => route.kind == 'direct' && route.enabled != '0')
			|| routes.find((route) => route.enabled != '0');
		const initialDNS = dnsProfiles.find((profile) => profile.enabled != '0');
		steer.configureNamedSection(s, steer.creationDefaults('rules', {
			dns_profile: initialDNS?.['.name'] || '', route: directRoute?.['.name'] || ''
		}), defaultRule?.['.name']);
		steer.configureOrdering(s, 'rules');
		const orderedSection = s;
		s.addremove = true;
		s.nodescriptions = true;
		s.sectiontitle = function(sid) {
			return uci.get('steer', sid, 'name') || (uci.get('steer', sid, 'default') == '1' ? _('Default') : _('Rule'));
		};
		s.addbtntitle = _('Add steering rule');
		s.filter = function(sectionId) {
			return uci.get('steer', sectionId, 'default') != '1';
		};
		s.tab('intent', _('Rule action'));
		s.tab('match', _('Match'));

		o = s.taboption('intent', form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;

		o = s.taboption('intent', form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;
		o.modalonly = true;

		o = s.taboption('intent', form.DummyValue, '_match', _('Match'));
		o.textvalue = matchSummary;
		o.cfgvalue = matchSummary;
		o.summaryTokens = matchSummaryTokens;
		o.dnsContinues = matchDNSContinues;

		o = s.taboption('intent', form.ListValue, 'dns_profile', _('DNS profile'));
		o.rmempty = false;
		o.editable = true;
		addReferences(o, dnsReferences);

		o = s.taboption('intent', form.ListValue, 'route', _('Route'));
		o.rmempty = false;
		o.editable = true;
		addReferences(o, routeReferences);

		if (inboundReferences.length) {
			o = s.taboption('match', form.MultiValue, 'inbound', _('Local proxy entry'));
			o.modalonly = true;
			addReferences(o, inboundReferences);
			o.description = _('Optionally limit this rule to one or more user-created local proxy endpoints.');
		}

		if (ruleSetReferences.length) {
			o = s.taboption('match', form.MultiValue, 'rule_set', _('Remote rule-sets'));
			o.modalonly = true;
			addReferences(o, ruleSetReferences);
			o.description = _('Match traffic against one or more subscribed remote sing-box rule-sets.');
		}

		o = s.taboption('match', MatchEditor, 'domain_match', _('Domain match'));
		o.modalonly = true;
		o.placeholder = 'domain:example.com\nfull:www.example.com\nkeyword\ngeosite:geolocation-!cn\nregexp:^api\\d+\\.example\\.com$';
		configureMatchEditor(o, catalog, 'domain');
		o.description = _('One expression per line. Matches by domain, prefix, regular expression or GeoSite.') + ' ' + o.description;

		o = s.taboption('match', MatchEditor, 'ip_match', _('Destination IP match'));
		o.modalonly = true;
		o.placeholder = '1.1.1.1\n10.0.0.0/8\ngeoip:cn';
		configureMatchEditor(o, catalog, 'ip');
		o.description = _('One IP, CIDR or geoip: expression per line.') + ' ' + o.description;

		o = s.taboption('match', form.DynamicList, 'source_ip_cidr', _('Client IP/CIDR'));
		o.modalonly = true;
		o.datatype = 'cidr';
		o.description = _('Use stable DHCP leases or stable IPv6 addresses when a rule belongs to one device.');

		o = s.taboption('match', form.DynamicList, 'source_mac_address', _('Client MAC address'));
		o.modalonly = true;
		o.datatype = 'macaddr';
		o.description = _('Matches LAN clients by MAC address. Cannot be combined with a local proxy inbound.');

		o = s.taboption('match', form.MultiValue, 'network', _('Network'));
		o.modalonly = true;
		o.description = _('Connection stage only.');
		uiSpec.rule_networks.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));

		o = s.taboption('match', form.MultiValue, 'protocol', _('Detected protocol'));
		o.modalonly = true;
		o.description = _('Connection stage only.');
		uiSpec.rule_protocols.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));

		o = s.taboption('match', form.DynamicList, 'port', _('Destination ports'));
		o.modalonly = true;
		o.datatype = 'port';
		o.description = _('Exact ports only. Evaluated during connection stage.');

		o = s.taboption('match', form.DynamicList, 'port_range', _('Destination port ranges'));
		o.modalonly = true;
		o.placeholder = '30000:31000';
		o.validate = validatePortRange;
		o.description = _('Port ranges in start:end format. Evaluated during connection stage.');

		s = m.section(form.TableSection, 'rule', _('Default'));
		s.anonymous = false;
		s.addremove = false;
		s.sortable = false;
		s.nodescriptions = true;
		s.sectiontitle = function() {
			return _('Default');
		};
		s.filter = function(sectionId) {
			return uci.get('steer', sectionId, 'default') == '1';
		};
		s.description = _('Default is always enabled and fixed after every ordered rule. Only its DNS profile and route can be changed.');

		o = s.option(form.ListValue, 'dns_profile', _('DNS profile'));
		o.rmempty = false;
		addReferences(o, dnsReferences);

		o = s.option(form.ListValue, 'route', _('Route'));
		o.rmempty = false;
		addReferences(o, routeReferences);

		return m.render().then((formNode) => steer.focusSection(orderedSection, 'rule')
			.then((focused) => focused || steer.focusSection(rsSec, 'rule_set'))
			.then(() => {
			formNode?.querySelector?.('#cbi-steer-main')?.classList?.add('steer-named-grid');
			return E('div', { 'class': 'steer-page steer-form-page' }, [
				E('div', { 'class': 'steer-header' }, [
					E('div', { 'class': 'steer-header__title' }, [
						E('span', { 'class': 'steer-header__name' }, _('Rules & Bypass'))
					])
				]),
				formNode
			]);
		}));
	},

	handleSaveApply: function(ev, mode) {
		return steer.apply(this, ev, mode);
	}
});
