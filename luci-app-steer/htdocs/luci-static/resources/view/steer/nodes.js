/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require form';
'require uci';
'require ui';
'require view';
'require rpc';
'require steer as steer';
'require steer.ui-spec as uiSpec';

const callSubUpdate = rpc.declare({ object: 'luci.steer', method: 'subscription_update', params: [ 'id' ], expect: { '': {} } });
const callSubNodes = rpc.declare({ object: 'luci.steer', method: 'subscription_nodes', params: [ 'id' ], expect: { '': {} } });

function isSystemRoute(sectionId) {
	const kind = uci.get('steer', sectionId, 'kind');
	return kind == 'direct' || kind == 'block' || sectionId == 'direct' || sectionId == 'block';
}

function routeKindLabel(kind) {
	switch (kind) {
	case 'direct': return _('Direct');
	case 'block': return _('Reject');
	case 'single': return steer.uiSpecLabel('Single node');
	case 'wireguard': return steer.uiSpecLabel('WireGuard');
	default: return _('Route');
	}
}

function protocolLabel(value) {
	const label = uiSpec.node_types.find((item) => item.value == value)?.label;
	return label ? steer.uiSpecLabel(label) : (value || '—');
}

function addGeneratedNodeField(section, field) {
	let widget = form.Value;
	if (field.control == 'boolean')
		widget = form.Flag;
	else if (field.control == 'select' || field.control == 'select-integer')
		widget = form.ListValue;
	else if (field.control == 'string-list')
		widget = form.DynamicList;
	else if (field.multiline)
		widget = form.TextValue;

	const option = section.option(widget, field.key, steer.uiSpecLabel(field.label));
	option.modalonly = true;
	option.rmempty = true;
	option.optional = true;
	if (field.control == 'password' && !field.multiline)
		option.password = true;
	if (field.control == 'integer')
		option.datatype = 'uinteger';
	if (field.multiline) {
		option.rows = 6;
		if (field.sensitive) {
			const baseRenderWidget = option.renderWidget;
			option.renderWidget = function() {
				const el = baseRenderWidget.apply(this, arguments);
				const textarea = el?.matches?.('textarea') ? el : el?.querySelector?.('textarea');
				if (textarea) {
					textarea.setAttribute('autocomplete', 'off');
					textarea.setAttribute('autocapitalize', 'off');
					textarea.setAttribute('spellcheck', 'false');
				}
				return el;
			};
		}
	}
	if (field.placeholder)
		option.placeholder = field.placeholder;
	if (field.default !== undefined)
		option.default = typeof(field.default) == 'boolean' ? (field.default ? '1' : '0') : String(field.default);
	if (field.key == 'hop_interval' || field.key == 'heartbeat')
		option.validate = (_sectionId, value) => steer.validateInput('positive_duration', value);
	(field.options || []).forEach((item) => option.value(item.value, steer.uiSpecLabel(item.label)));

	if (field.when) {
		field.types.forEach((type) => field.when.values.forEach((value) => {
			option.depends({ type: type, [field.when.field]: value });
		}));
	}
	else {
		field.types.forEach((type) => option.depends('type', type));
	}
	return option;
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('steer'),
			L.resolveDefault(callSubNodes(''), {})
		]);
	},

	render: function([ , subNodesResp ]) {
		steer.loadStyle(this);

		const m = new form.Map('steer', '');
		const nodes = uci.sections('steer', 'node') || [];
		const routes = uci.sections('steer', 'route') || [];
		const subNodes = [];
		(subNodesResp?.subscriptions || []).forEach((sub) => {
			(sub.nodes || []).forEach((n) => { if (n.id) subNodes.push(n); });
		});

		const nodeRefs = steer.disambiguateReferences([
			...nodes.map((n) => ({
				id: n['.name'],
				label: n.name || _('Unnamed'),
				detail: n.server && n.server_port ? '%s:%s'.format(n.server, n.server_port) : (n.type || '')
			})),
			...subNodes.map((n) => ({
				id: n.id,
				label: n.name || _('Unnamed'),
				detail: n.server && n.server_port ? '%s:%s'.format(n.server, n.server_port) : (n.type || '')
			}))
		]);
		const nodeLabel = {};
		nodeRefs.forEach((r) => { nodeLabel[r.id] = r.label; });

		const singleRouteRefs = steer.disambiguateReferences(
			routes.filter((r) => r.kind == 'single').map((r) => ({
				id: r['.name'],
				label: r.name || _('Unnamed'),
				detail: _('Node: %s').format(r.node ? (nodeLabel[r.node] || _('Missing node')) : _('not selected'))
			}))
		);
		const routeLabel = {};
		routes.forEach((r) => {
			if (r.name)
				routeLabel[r['.name']] = r.name;
			else if (r.kind == 'direct')
				routeLabel[r['.name']] = _('Direct');
			else if (r.kind == 'block')
				routeLabel[r['.name']] = _('Reject');
			else
				routeLabel[r['.name']] = _('Unnamed');
		});
		singleRouteRefs.forEach((r) => { routeLabel[r.id] = r.label; });

		// 1. Routes (路由组)
		const rSec = m.section(form.GridSection, 'route', _('Routes'));
		steer.configureNamedSection(rSec, steer.creationDefaults('routes'));
		steer.configureOrdering(rSec, 'routes');
		steer.configureRemovalGuard(rSec, (sectionId) => steer.collectionReferences('routes', sectionId),
			_('Route is still referenced'));
		const guardedRouteRemove = rSec.handleRemove;
		rSec.handleRemove = function(sectionId, ev) {
			if (isSystemRoute(sectionId)) {
				ui.addNotification(_('System route cannot be removed'),
					E('p', {}, _('System routes (Direct and Reject) cannot be deleted.')), 'warning');
				return;
			}
			return guardedRouteRemove.call(this, sectionId, ev);
		};
		const baseRouteRowActions = rSec.renderRowActions;
		rSec.renderRowActions = function(sectionId) {
			const cell = baseRouteRowActions.call(this, sectionId);
			if (isSystemRoute(sectionId)) {
				const removeBtn = cell?.querySelector?.('.cbi-button-remove');
				if (removeBtn) {
					removeBtn.disabled = true;
					removeBtn.title = _('System routes cannot be deleted.');
				}
			}
			return cell;
		};
		rSec.addremove = true;
		rSec.nodescriptions = true;
		rSec.sectiontitle = function(sid) {
			return routeLabel[sid] || (uci.get('steer', sid, 'name') || _('Unnamed'));
		};

		let o = rSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;
		o.cfgvalue = function(sid) {
			if (uci.get('steer', sid, 'kind') == 'direct' || sid == 'direct')
				return '1';
			const val = uci.get('steer', sid, 'enabled');
			return val == null ? this.default : val;
		};
		o.renderWidget = function(sid, optionIndex, cfgvalue) {
			const widget = form.Flag.prototype.renderWidget.apply(this, arguments);
			const kind = uci.get('steer', sid, 'kind');
			if (kind == 'direct' || sid == 'direct' || ((kind == 'block' || sid == 'block') && cfgvalue != '0')) {
				const input = widget?.matches?.('input') ? widget : widget?.querySelector?.('input[type="checkbox"]');
				if (input) {
					input.disabled = true;
					input.setAttribute?.('disabled', 'disabled');
					input.title = _('System routes cannot be disabled.');
				}
			}
			return widget;
		};
		o.write = function(sid, value) {
			const kind = uci.get('steer', sid, 'kind');
			if (kind == 'direct' || sid == 'direct') {
				uci.set('steer', sid, 'enabled', '1');
				return;
			}
			if ((kind == 'block' || sid == 'block') && uci.get('steer', sid, 'enabled') != '0' && value == '0') {
				uci.set('steer', sid, 'enabled', '1');
				return;
			}
			uci.set('steer', sid, 'enabled', value);
		};
		o.remove = function(sid) {
			const kind = uci.get('steer', sid, 'kind');
			if (kind == 'direct' || sid == 'direct' ||
				((kind == 'block' || sid == 'block') && uci.get('steer', sid, 'enabled') != '0')) {
				uci.set('steer', sid, 'enabled', '1');
				return;
			}
			uci.unset('steer', sid, 'enabled');
		};

		o = rSec.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;
		o.textvalue = function(sid) {
			return uci.get('steer', sid, 'name') || routeKindLabel(uci.get('steer', sid, 'kind'));
		};

		o = rSec.option(form.ListValue, 'kind', _('Kind'));
		o.value('single', steer.uiSpecLabel('Single node'));
		o.rmempty = false;
		o.textvalue = function(sid) {
			return routeKindLabel(uci.get('steer', sid, 'kind'));
		};
		o.cfgvalue = function(sid) {
			return uci.get('steer', sid, 'kind') || 'single';
		};
		o.formvalue = function(sid) {
			if (isSystemRoute(sid))
				return uci.get('steer', sid, 'kind') || (sid == 'block' ? 'block' : 'direct');
			return form.ListValue.prototype.formvalue.apply(this, arguments);
		};
		o.renderWidget = function(sid, optionIndex, cfgvalue) {
			if (isSystemRoute(sid)) {
				const kind = uci.get('steer', sid, 'kind') || (sid == 'block' ? 'block' : 'direct');
				return E('div', { 'id': this.cbid(sid) }, [
					E('span', { 'class': 'steer-pill' + (kind == 'direct' ? ' is-ok' : '') }, routeKindLabel(kind))
				]);
			}
			return form.ListValue.prototype.renderWidget.apply(this, arguments);
		};
		o.write = function(sid, value) {
			if (isSystemRoute(sid))
				return;
			uci.set('steer', sid, 'kind', value || 'single');
		};
		o.remove = function(sid) {
			if (isSystemRoute(sid))
				return;
			uci.unset('steer', sid, 'kind');
		};

		o = rSec.option(form.ListValue, 'node', _('Primary Node'));
		o.value('', '—');
		nodeRefs.forEach((r) => o.value(r.id, r.label));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'node');
			return v ? (nodeLabel[v] || _('Missing node')) : '—';
		};
		o.depends('kind', 'single');
		o.rmempty = true;

		o = rSec.option(form.ListValue, 'udp_node', _('UDP Node'));
		o.value('', _('Same as Primary'));
		nodeRefs.forEach((r) => o.value(r.id, r.label));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'udp_node');
			return v ? (nodeLabel[v] || _('Missing node')) : _('Same as Primary');
		};
		o.depends('kind', 'single');
		o.rmempty = true;

		o = rSec.option(form.ListValue, 'detour', _('Detour Route'));
		o.value('', '—');
		singleRouteRefs.forEach((r) => o.value(r.id, r.label));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'detour');
			return v ? (routeLabel[v] || _('Missing route')) : '—';
		};
		o.depends('kind', 'single');
		o.rmempty = true;
		o.modalonly = true;

		// 2. Subscriptions (订阅源)
		const subSec = m.section(form.GridSection, 'subscription', _('Subscriptions'));
		steer.configureNamedSection(subSec, steer.creationDefaults('subscriptions'));
		steer.configureOrdering(subSec, 'subscriptions');
		steer.configureRemovalGuard(subSec,
			(sectionId) => steer.collectionReferences('subscriptions', sectionId, subNodesResp),
			_('Subscription cannot be removed'));
		subSec.addremove = true;
		subSec.nodescriptions = true;

		o = subSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = subSec.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;

		o = subSec.option(form.Value, 'url', _('Subscription URL'));
		o.rmempty = false;
		o.validate = (_sectionId, value) => steer.validateInput('subscription_url', value);
		o.textvalue = function(sid) {
			const raw = uci.get('steer', sid, 'url') || '';
			try { return new URL(raw).host || raw; } catch (_) { return raw; }
		};

		o = subSec.option(form.Value, 'update_interval', _('Update Interval'));
		o.default = uiSpec.subscription_update_interval_default;
		o.placeholder = uiSpec.subscription_update_interval_default;
		o.validate = (_sectionId, value) => steer.validateInput('positive_duration', value);
		o.rmempty = true;

		o = subSec.option(form.Button, '_refresh', _('Actions'));
		o.inputtitle = _('Update Now');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(_ev, sectionId) {
			return L.resolveDefault(callSubUpdate(sectionId), {}).then((res) => {
				ui.addNotification(null, E('p', {}, res?.ok ? _('Subscription updated.') : steer.subscriptionErrorText(res)),
					res?.ok ? 'info' : 'danger');
			});
		};

		// 3. Proxy Nodes (手动代理节点)
		const nSec = m.section(form.GridSection, 'node', _('Proxy Nodes'));
		steer.configureNamedSection(nSec, steer.creationDefaults('nodes'));
		steer.configureOrdering(nSec, 'nodes');
		steer.configureRemovalGuard(nSec, (sectionId) => steer.collectionReferences('nodes', sectionId),
			_('Node is still referenced'));
		nSec.addremove = true;
		nSec.nodescriptions = true;

		o = nSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = nSec.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;

		o = nSec.option(form.ListValue, 'type', _('Protocol'));
		uiSpec.node_types.forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.rmempty = false;
		o.editable = true;
		o.textvalue = function(sid) {
			return protocolLabel(uci.get('steer', sid, 'type'));
		};

		o = nSec.option(form.Value, 'server', _('Server'));
		o.rmempty = false;
		o.placeholder = 'example.com or IP';
		uiSpec.node_types.filter((item) => item.value != 'tor').forEach((item) => o.depends('type', item.value));
		o.textvalue = function(sid) {
			return uci.get('steer', sid, 'type') == 'tor' ? _('Local') : (uci.get('steer', sid, 'server') || '—');
		};

		o = nSec.option(form.Value, 'server_port', _('Port'));
		o.datatype = 'port';
		o.rmempty = false;
		o.default = '443';
		uiSpec.node_types.filter((item) => item.value != 'tor').forEach((item) => o.depends('type', item.value));
		o.textvalue = function(sid) {
			return uci.get('steer', sid, 'type') == 'tor' ? '—' : (uci.get('steer', sid, 'server_port') || '—');
		};

		uiSpec.node_fields
			.filter((field) => ![ 'enabled', 'name', 'server', 'server_port' ].includes(field.key))
			.forEach((field) => addGeneratedNodeField(nSec, field));

		return m.render().then((formNode) =>
			steer.focusSection(rSec, 'route')
				.then((focused) => focused || steer.focusSection(subSec, 'subscription'))
				.then((focused) => focused || steer.focusSection(nSec, 'node'))
				.then(() => formNode)
		);
	},

	handleSaveApply: function(ev, mode) {
		return steer.apply(this, ev, mode);
	}
});
