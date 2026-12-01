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

const UDP_CAPABLE_TYPES = new Set([ 'hysteria2', 'hysteria', 'tuic', 'shadowsocks' ]);

function asList(value) {
	if (value == null) return [];
	return (Array.isArray(value) ? value : [ value ])
		.map((item) => String(item || '').trim())
		.filter(Boolean);
}

function dedupeList(values) {
	const seen = new Set();
	const out = [];
	asList(values).forEach((item) => {
		if (!seen.has(item)) {
			seen.add(item);
			out.push(item);
		}
	});
	return out;
}

function routePoolFromSection(section, singleKey, listKey) {
	const list = dedupeList(section?.[listKey]);
	if (list.length) return list;
	const single = section?.[singleKey];
	return single ? [ String(single).trim() ] : [];
}

function routePoolFromUCI(sid, singleKey, listKey) {
	const list = dedupeList(uci.get('steer', sid, listKey));
	if (list.length) return list;
	const single = uci.get('steer', sid, singleKey);
	return single ? [ String(single).trim() ] : [];
}

function writeNormalizedPool(sid, singleKey, listKey, values) {
	const normalized = dedupeList(values);
	if (normalized.length === 0) {
		uci.unset('steer', sid, singleKey);
		uci.unset('steer', sid, listKey);
	}
	else if (normalized.length === 1) {
		uci.set('steer', sid, singleKey, normalized[0]);
		uci.unset('steer', sid, listKey);
	}
	else {
		uci.unset('steer', sid, singleKey);
		uci.set('steer', sid, listKey, normalized);
	}
}

function isSystemRoute(sectionId) {
	const kind = uci.get('steer', sectionId, 'kind');
	return kind == 'direct' || kind == 'block' || sectionId == 'direct' || sectionId == 'block';
}

function isSingleRoute(sectionId) {
	return !isSystemRoute(sectionId) && (uci.get('steer', sectionId, 'kind') || 'single') == 'single';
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
				detail: n.server && n.server_port ? '%s:%s'.format(n.server, n.server_port) : (n.type || ''),
				type: n.type || ''
			})),
			...subNodes.map((n) => ({
				id: n.id,
				label: n.name || _('Unnamed'),
				detail: n.server && n.server_port ? '%s:%s'.format(n.server, n.server_port) : (n.type || ''),
				type: n.type || ''
			}))
		]);
		const nodeLabel = {};
		const nodeType = {};
		nodeRefs.forEach((r) => {
			nodeLabel[r.id] = r.label;
			nodeType[r.id] = r.type || '';
		});

		const singleRouteRefs = steer.disambiguateReferences(
			routes.filter((r) => r.kind == 'single').map((r) => {
				const primary = routePoolFromSection(r, 'node', 'nodes');
				const summary = primary.length
					? (nodeLabel[primary[0]] || _('Missing node')) + (primary.length > 1 ? ' +%d'.format(primary.length - 1) : '')
					: _('not selected');
				return {
					id: r['.name'],
					label: r.name || _('Unnamed'),
					detail: _('Node: %s').format(summary)
				};
			})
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

		const configureNodePoolOption = (option, config) => {
			const liveState = {};
			const refreshers = {};

			const getIds = (sid) => dedupeList(
				liveState[sid] !== undefined ? liveState[sid] : option.cfgvalue(sid)
			);

			const setIds = (sid, nextIds) => {
				const prevIds = getIds(sid);
				liveState[sid] = dedupeList(nextIds);
				refreshers[sid]?.();
				config.onChange?.(sid, prevIds, liveState[sid]);
			};

			option.liveIds = getIds;
			option.setLiveIds = (sid, nextIds) => {
				liveState[sid] = dedupeList(nextIds);
				refreshers[sid]?.();
			};
			option.refreshWidget = (sid) => refreshers[sid]?.();
			option.depends('kind', 'single');
			option.rmempty = true;
			option.optional = config.optional === true;
			if (config.description)
				option.description = config.description;

			option.cfgvalue = function(sid) {
				return routePoolFromUCI(sid, config.singleKey, config.listKey);
			};
			option.formvalue = function(sid) {
				return getIds(sid);
			};
			option.write = function(sid, value) {
				if (isSystemRoute(sid)) return;
				writeNormalizedPool(sid, config.singleKey, config.listKey, value);
			};
			option.remove = function(sid) {
				if (isSystemRoute(sid)) return;
				writeNormalizedPool(sid, config.singleKey, config.listKey, []);
			};
			option.textvalue = function(sid) {
				return config.formatText(sid, routePoolFromUCI(sid, config.singleKey, config.listKey));
			};
			option.renderWidget = function(sid, _optionIndex, cfgvalue) {
				liveState[sid] = dedupeList(cfgvalue != null ? cfgvalue : this.cfgvalue(sid));
				const root = E('div', { 'id': this.cbid(sid), 'class': 'steer-pool-editor' });
				const listHost = E('div', { 'class': 'steer-pool-list' });
				const addHost = E('div', { 'class': 'steer-pool-add' });

				const renderContent = () => {
					const selected = getIds(sid);
					if (!selected.length) {
						listHost.replaceChildren(E('div', { 'class': 'steer-muted' }, config.emptyText));
					}
					else {
						listHost.replaceChildren(...selected.map((nodeId, index) => {
							const typeText = nodeType[nodeId] ? protocolLabel(nodeType[nodeId]) : '';
							const labelText = nodeLabel[nodeId] || _('Missing node');
							return E('div', { 'class': 'steer-pool-item', 'data-node-id': nodeId }, [
								E('span', { 'class': 'steer-pill steer-pool-rank' }, '#%d'.format(index + 1)),
								E('span', { 'class': 'steer-pool-label', 'title': labelText }, labelText),
								typeText ? E('span', { 'class': 'steer-subtle steer-mono' }, typeText) : '',
								E('div', { 'class': 'steer-pool-actions' }, [
									E('button', {
										'type': 'button',
										'class': 'cbi-button',
										'title': _('Move up'),
										'disabled': index === 0 ? true : null,
										'click': () => {
											const cur = getIds(sid);
											if (index <= 0 || index >= cur.length) return;
											const next = cur.slice();
											const tmp = next[index - 1];
											next[index - 1] = next[index];
											next[index] = tmp;
											setIds(sid, next);
										}
									}, '↑'),
									E('button', {
										'type': 'button',
										'class': 'cbi-button',
										'title': _('Move down'),
										'disabled': index === selected.length - 1 ? true : null,
										'click': () => {
											const cur = getIds(sid);
											if (index < 0 || index >= cur.length - 1) return;
											const next = cur.slice();
											const tmp = next[index + 1];
											next[index + 1] = next[index];
											next[index] = tmp;
											setIds(sid, next);
										}
									}, '↓'),
									E('button', {
										'type': 'button',
										'class': 'cbi-button cbi-button-negative',
										'title': _('Remove'),
										'click': () => {
											const next = getIds(sid).filter((_id, idx) => idx !== index);
											setIds(sid, next);
										}
									}, '×')
								])
							]);
						}));
					}

					const addSpec = config.buildAddSpec(sid, selected);
					const optionChildren = [
						E('option', { 'value': '' }, addSpec.placeholder)
					];
					addSpec.groups.forEach((group) => {
						if (!group.items.length) return;
						const opts = group.items.map((item) => {
							const suffix = item.type ? ' (%s)'.format(protocolLabel(item.type)) : '';
							return E('option', { 'value': item.id }, item.label + suffix);
						});
						if (group.label)
							optionChildren.push(E('optgroup', { 'label': group.label }, opts));
						else
							optionChildren.push(...opts);
					});

					const selectEl = E('select', {
						'class': 'cbi-input-select',
						'disabled': addSpec.totalAvailable === 0 ? true : null,
						'change': (ev) => {
							const val = String(ev?.target?.value || ev?.currentTarget?.value || selectEl.value || '').trim();
							if (!val) return;
							selectEl.value = '';
							setIds(sid, [ ...getIds(sid), val ]);
						}
					}, optionChildren);

					const addNodes = [ selectEl ];
					if (addSpec.suggestIds?.length) {
						const sameSuggest = selected.length === addSpec.suggestIds.length &&
							addSpec.suggestIds.every((id, idx) => selected[idx] === id);
						if (!sameSuggest) {
							addNodes.push(E('button', {
								'type': 'button',
								'class': 'btn cbi-button-action',
								'click': () => setIds(sid, addSpec.suggestIds)
							}, _('Suggest UDP-capable')));
						}
					}
					addHost.replaceChildren(...addNodes);
				};

				refreshers[sid] = renderContent;
				renderContent();
				root.replaceChildren(listHost, addHost);
				return root;
			};

			return option;
		};

		const primaryOpt = configureNodePoolOption(rSec.option(form.Value, 'nodes', _('Candidate Nodes')), {
			singleKey: 'node',
			listKey: 'nodes',
			optional: false,
			emptyText: _('No nodes selected.'),
			description: _('Ordered candidate nodes; the first node is the initial selection. Selecting 2 or more enables automatic failover and live switching.'),
			formatText: function(sid, ids) {
				if (!isSingleRoute(sid) || !ids.length) return '—';
				const first = nodeLabel[ids[0]] || _('Missing node');
				return ids.length > 1 ? '%s +%d'.format(first, ids.length - 1) : first;
			},
			buildAddSpec: function(_sid, selected) {
				const available = nodeRefs.filter((r) => !selected.includes(r.id));
				return {
					placeholder: available.length ? _('-- Add Node --') : _('All nodes added'),
					totalAvailable: available.length,
					groups: [ { label: '', items: available } ]
				};
			},
			onChange: function(sid, prevIds, nextIds) {
				const removed = prevIds.filter((id) => !nextIds.includes(id));
				if (removed.length) {
					const currentUDP = udpOpt.liveIds(sid);
					const pruned = currentUDP.filter((id) => !removed.includes(id));
					if (pruned.length !== currentUDP.length)
						udpOpt.setLiveIds(sid, pruned);
				}
				udpOpt.refreshWidget?.(sid);
			}
		});

		const udpOpt = configureNodePoolOption(rSec.option(form.Value, 'udp_nodes', _('UDP Nodes')), {
			singleKey: 'udp_node',
			listKey: 'udp_nodes',
			optional: true,
			emptyText: _('Same as Primary'),
			description: _('Optional UDP subset from primary nodes (empty follows primary). UDP-capable protocols such as Hysteria2, Hysteria, TUIC, and Shadowsocks are suggested.'),
			formatText: function(sid, ids) {
				if (!isSingleRoute(sid)) return '—';
				if (!ids.length) return _('Same as Primary');
				const first = nodeLabel[ids[0]] || _('Missing node');
				return ids.length > 1 ? 'UDP: %s +%d'.format(first, ids.length - 1) : 'UDP: %s'.format(first);
			},
			buildAddSpec: function(sid, selected) {
				const primaryIds = primaryOpt.liveIds(sid);
				const primaryItems = primaryIds.map((id) => ({
					id,
					label: nodeLabel[id] || _('Missing node'),
					type: nodeType[id] || ''
				}));
				const available = primaryItems.filter((item) => !selected.includes(item.id));
				const udpCapable = available.filter((item) => UDP_CAPABLE_TYPES.has(item.type));
				const others = available.filter((item) => !UDP_CAPABLE_TYPES.has(item.type));
				const suggestIds = primaryIds.filter((id) => UDP_CAPABLE_TYPES.has(nodeType[id]));
				const placeholder = primaryIds.length === 0
					? _('Select primary candidate nodes first')
					: (available.length === 0 ? _('All primary nodes added') : _('-- Add Node --'));
				const groups = (udpCapable.length > 0 && others.length > 0)
					? [
						{ label: _('UDP-capable (Suggested)'), items: udpCapable },
						{ label: _('Other primary nodes'), items: others }
					]
					: [ { label: '', items: udpCapable.length ? udpCapable : others } ];
				return {
					placeholder,
					totalAvailable: available.length,
					groups,
					suggestIds
				};
			}
		});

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
