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

function enabledFlag(value) {
	return value === true || value === 1 || value === '1' || value === 'true';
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

function routeLabel(route) {
	if (route?.name) return route.name;
	if (route?.kind == 'direct' || route?.kind == 'block') return routeKindLabel(route.kind);
	return route?.['.name'] || routeKindLabel(route?.kind);
}

function protocolLabel(value) {
	const label = uiSpec.node_types.find((item) => item.value == value)?.label;
	return label ? steer.uiSpecLabel(label) : (value || '—');
}

function hasPendingSteerChanges(changes) {
	if (Array.isArray(changes))
		return changes.length > 0;
	if (Array.isArray(changes?.steer))
		return changes.steer.length > 0;
	return changes?.steer != null && Object.keys(changes.steer).length > 0;
}

function subscriptionInventoryAvailable(inventory) {
	return inventory?.ok !== false && Array.isArray(inventory?.subscriptions);
}

function subscriptionOperationGate(permissions) {
	const reasonFor = function(disabledReason, method) {
		if (permissions?.[method] !== true)
			return _('Your session does not have permission to perform this action.');
		return disabledReason || '';
	};
	return {
		bind: function(button, disabledReason, method) {
			if (!button) return button;
			const reason = reasonFor(disabledReason, method);
			button.disabled = reason != '';
			button.title = reason;
			return button;
		},
		blockedReason: function(disabledReason, method) {
			return Promise.resolve(reasonFor(disabledReason, method));
		}
	};
}

function probeOperationGate(initialChanges, allowed) {
	let pending = hasPendingSteerChanges(initialChanges);
	const buttons = [];
	const updateButton = function(entry) {
		const reason = !allowed ? _('Your session does not have permission to test committed Nodes or Routes.')
			: (pending ? _('Pending Steer changes must be applied or discarded before testing committed Nodes or Routes.')
				: entry.disabledReason);
		entry.button.disabled = reason != '';
		entry.button.title = reason || entry.button._steerProbeResultTitle || entry.title;
	};
	const updateButtons = function() { buttons.forEach(updateButton); };
	const refresh = function() {
		return uci.changes().then((changes) => {
			pending = hasPendingSteerChanges(changes);
			updateButtons();
			return allowed && !pending;
		});
	};
	const stateChanged = function() { refresh(); };
	window.addEventListener?.('steer-uci-state-changed', stateChanged);
	window.addEventListener?.('focus', stateChanged);
	return {
		bind: function(button, title, disabledReason) {
			if (!button) return button;
			const entry = { button, title: title || button.title || '', disabledReason: disabledReason || '' };
			buttons.push(entry);
			updateButton(entry);
			return button;
		},
		clear: function() { buttons.length = 0; },
		bindForm: function(formNode) {
			const selector = 'output[for$="._connect_speedtest"] button, output[for$="._download_speedtest"] button, output[for$="._route_connect_test"] button, output[for$="._route_download_test"] button';
			Array.from(formNode?.querySelectorAll?.(selector) || []).forEach((button) =>
				this.bind(button, button.title, button._steerProbeDisabledReason));
		},
		allow: function(disabledReason) {
			if (!allowed) {
				ui.addNotification(_('Probe is not permitted'), E('p', {}, _('Your session does not have permission to test committed Nodes or Routes.')), 'warning');
				return Promise.resolve(false);
			}
			return refresh().then((canRun) => {
				if (!canRun)
					ui.addNotification(_('Probe is locked'), E('p', {}, _('Apply or discard pending Steer changes before testing the committed configuration.')), 'warning');
				else if (disabledReason)
					ui.addNotification(_('Probe is unavailable'), E('p', {}, disabledReason), 'warning');
				return canRun && !disabledReason;
			});
		},
		refresh
	};
}

function setSpeedtestButton(button, state, label, detail) {
	if (!button) return;
	button.disabled = state == 'testing';
	button.classList?.toggle?.('spinning', state == 'testing');
	button.classList?.toggle?.('cbi-button-positive', state == 'success');
	button.classList?.toggle?.('cbi-button-negative', state == 'error');
	button.textContent = label;
	button.title = detail || '';
	button._steerProbeResultTitle = state == 'testing' ? '' : (detail || '');
}

function latestProbePresentation(result) {
	if (!result)
		return null;
	const tested = new Date(result.tested_at);
	const testedAt = Number.isNaN(tested.getTime()) ? '—' : tested.toLocaleString();
	const base = result.ok ? (result.summary || _('Succeeded')) : _('Failed');
	const compact = result.stale ? '%s (%s)'.format(base, _('Outdated')) : base;
	const detail = [
		_('Tested at'), testedAt, result.stale ? _('Outdated') : '',
		result.ok ? _('Succeeded') : _('Failed'), result.ok ? result.summary : result.error_summary
	].filter(Boolean).join(' · ');
	return { compact, detail, ok: result.ok === true, stale: result.stale === true };
}

function findLatestProbe(probeResults, scope, objectId, kind) {
	return (probeResults?.latest_results || []).find((result) =>
		result.scope == scope && result.object_id == objectId && result.kind == kind);
}

function renderLatestProbe(output, result) {
	if (!output) return;
	const latest = latestProbePresentation(result);
	if (!latest) {
		output.className = 'steer-probe-latest';
		output.title = '';
		output.style.display = 'none';
		output.replaceChildren();
		return;
	}
	output.style.display = '';
	output.className = 'steer-probe-latest' + (latest.stale ? ' is-stale' : (latest.ok ? ' is-ok' : ' is-error'));
	output.title = latest.detail;
	output.replaceChildren(latest.compact);
}

function nodeProbeMetric(result, mode) {
	if (!result || result.scope != 'nodes' || result.kind != mode || result.ok !== true || result.stale === true)
		return null;
	const value = result.metric_value;
	return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : null;
}

function nodeDisplaySortState() {
	const contract = uiSpec.node_display_sorting || {};
	const query = new URLSearchParams(window.location.search || '');
	const requestedMode = query.get('node_sort') || 'default';
	const requestedDirection = query.get('node_sort_direction') || contract.default_direction || 'best_first';
	return {
		mode: (contract.modes || []).includes(requestedMode) ? requestedMode : 'default',
		direction: (contract.direction_modes || []).includes(requestedDirection)
			? requestedDirection : (contract.default_direction || 'best_first')
	};
}

function sortNodeSectionIDs(sectionIds, mode, direction, probeResults) {
	const ids = (sectionIds || []).slice();
	if (mode == 'default') return ids;
	const latest = probeResults?.latest_results || [];
	const decorated = ids.map((sectionId, index) => {
		const result = latest.find((candidate) =>
			candidate.scope == 'nodes' && candidate.object_id == sectionId && candidate.kind == mode);
		const metric = nodeProbeMetric(result, mode);
		return { sectionId: sectionId, index: index, metric: metric, ranked: metric != null };
	});
	const contract = uiSpec.node_display_sorting || {};
	const goodDirection = mode == 'connect' ? contract.connect_direction : contract.download_direction;
	const metricDirection = direction == 'worst_first'
		? (goodDirection == 'ascending' ? 'descending' : 'ascending')
		: goodDirection;
	decorated.sort((left, right) => {
		if (left.ranked != right.ranked) return left.ranked ? -1 : 1;
		if (!left.ranked) return left.index - right.index;
		const compared = metricDirection == 'ascending'
			? left.metric - right.metric : right.metric - left.metric;
		return compared || left.index - right.index;
	});
	return decorated.map((entry) => entry.sectionId);
}

function nextNodeDisplaySort(mode) {
	const current = nodeDisplaySortState();
	const contract = uiSpec.node_display_sorting || {};
	if (mode == 'default') return { mode: 'default', direction: contract.default_direction || 'best_first' };
	if (current.mode == mode && current.direction == 'worst_first')
		return { mode: 'default', direction: contract.default_direction || 'best_first' };
	return {
		mode: mode,
		direction: current.mode == mode
			? (current.direction == 'best_first' ? 'worst_first' : 'best_first')
			: (contract.default_direction || 'best_first')
	};
}

function navigateNodeDisplaySort(mode) {
	const next = nextNodeDisplaySort(mode);
	const query = new URLSearchParams(window.location.search || '');
	if (next.mode == 'default') {
		query.delete('node_sort');
		query.delete('node_sort_direction');
	}
	else {
		query.set('node_sort', next.mode);
		query.set('node_sort_direction', next.direction);
	}
	window.location.href = (window.location.pathname || '') + (query.toString() ? '?' + query.toString() : '');
}

function decorateNodeSortHeaders(container, options) {
	const state = nodeDisplaySortState();
	const table = container?.querySelector?.('#cbi-steer-node table') || container?.querySelector?.('table');
	if (!table) return;
	const headers = Array.from(table.querySelectorAll('thead th'));
	const byWidgetSuffix = (suffix) => headers.find((header) =>
		String(header.getAttribute('data-widget') || '').endsWith(suffix));
	const byLabel = (label, suffix) => {
		const normalized = String(label || '').replace(/\s+/g, '');
		return headers.find((header) => String(header.textContent || '').replace(/\s+/g, '').includes(normalized))
			|| byWidgetSuffix(suffix);
	};
	const orderHeader = headers.find((header) => !header.hasAttribute('data-widget') && !header.classList?.contains('cbi-section-actions'));
	const install = (header, label, mode) => {
		if (!header) return;
		const active = state.mode == mode;
		const metricMode = mode != 'default';
		const direction = state.direction == 'best_first' ? '↑' : '↓';
		header.replaceChildren(E('button', {
			'class': 'steer-node-sort-header' + (active ? ' is-active' : ''),
			'type': 'button', 'aria-pressed': active ? 'true' : 'false',
			'title': metricMode ? label : _('Order'),
			'aria-label': active ? '%s %s'.format(label, direction) : label,
			'click': (ev) => { ev.preventDefault(); ev.stopPropagation(); navigateNodeDisplaySort(mode); }
		}, [ E('span', {}, label), active ? E('span', { 'class': 'steer-node-sort-arrow', 'aria-hidden': 'true' }, metricMode ? direction : '↑') : '' ]));
	};
	if (orderHeader && options?.orderHeader !== false)
		orderHeader.replaceChildren(_('Order'));
	install(byLabel(_('Connection test'), '_connect_speedtest'), _('Connection test'), 'connect');
	install(byLabel(_('Download test'), '_download_speedtest'), _('Download test'), 'download');
}

function decorateProbeOption(option, scope, kind, probeResults, disabledReasonFor) {
	const renderWidget = option.renderWidget;
	option.renderWidget = function(sectionId, optionIndex, cfgvalue) {
		const widget = typeof(renderWidget) == 'function'
			? renderWidget.call(this, sectionId, optionIndex, cfgvalue)
			: E('button', { 'class': 'cbi-button cbi-button-action', 'type': 'button' }, this.inputtitle || _('Test'));
		const button = widget?.matches?.('button') ? widget : widget?.querySelector?.('button');
		const output = E('small', { 'class': 'steer-probe-latest' });
		const result = findLatestProbe(probeResults, scope, sectionId, kind);
		renderLatestProbe(output, result);
		if (button) {
			const disabledReason = disabledReasonFor?.(sectionId) || '';
			button._steerProbeLabel = button.textContent || _('Test');
			button._steerProbeOutput = output;
			button._steerProbeScope = scope;
			button._steerProbeObjectID = sectionId;
			button._steerProbeKind = kind;
			button._steerProbeDisabledReason = disabledReason;
			if (disabledReason) {
				button.disabled = true;
				button.title = disabledReason;
			}
		}
		return E('div', { 'class': 'steer-probe-action' }, [ widget, output ]);
	};
}

function refreshLatestProbe(button) {
	return steer.probeResults().then((results) => {
		const latest = findLatestProbe(
			results, button?._steerProbeScope, button?._steerProbeObjectID, button?._steerProbeKind);
		renderLatestProbe(button?._steerProbeOutput, latest);
		return latest;
	});
}

function nodeProbeDisabledReason(sectionId) {
	return uci.get('steer', sectionId, 'enabled') == '0'
		? _('Disabled Nodes cannot be tested. Enable and apply this Node first.') : '';
}

function routeProbeDisabledReason(sectionId) {
	if (!isSingleRoute(sectionId))
		return _('System routes cannot be tested.');
	return uci.get('steer', sectionId, 'enabled') == '0'
		? _('Disabled Routes cannot be tested. Enable and apply this Route first.') : '';
}

function runSpeedtest(sectionId, download, button, gate, refreshAfter = true, disabledReason = nodeProbeDisabledReason(sectionId)) {
	return gate.allow(disabledReason).then((allowed) => {
		if (!allowed) return false;
		const idleLabel = button?._steerProbeLabel || _('Test');
		setSpeedtestButton(button, 'testing', _('Testing…'));
		return steer.speedtest(sectionId, download).then((result) => {
			setSpeedtestButton(button, result.ok ? 'success' : 'error', idleLabel,
				result.ok ? _('Succeeded') : (result.error_summary || steer.rpcErrorText(result) || _('See diagnostic logs for details.')));
			renderLatestProbe(button?._steerProbeOutput, result);
			return result.ok === true;
		}).catch(() => {
			setSpeedtestButton(button, 'error', idleLabel, _('See diagnostic logs for details.'));
			return refreshLatestProbe(button).then((latest) => latest?.ok === true).catch(() => false);
		});
	}).then((result) => refreshAfter ? gate.refresh().then(() => {
		if (nodeDisplaySortState().mode == (download ? 'download' : 'connect')) window.location.reload();
		return result;
	}) : result);
}

function runRouteSpeedtest(sectionId, download, button, gate) {
	return gate.allow(routeProbeDisabledReason(sectionId)).then((allowed) => {
		if (!allowed) return false;
		const idleLabel = button?._steerProbeLabel || _('Test');
		setSpeedtestButton(button, 'testing', _('Testing…'));
		return steer.routeSpeedtest(sectionId, download).then((result) => {
			setSpeedtestButton(button, result.ok ? 'success' : 'error', idleLabel,
				result.ok ? _('Succeeded') : (result.error_summary || steer.rpcErrorText(result) || _('See diagnostic logs for details.')));
			renderLatestProbe(button?._steerProbeOutput, result);
			return result.ok === true;
		}).catch(() => {
			setSpeedtestButton(button, 'error', idleLabel, _('See diagnostic logs for details.'));
			return refreshLatestProbe(button).then((latest) => latest?.ok === true).catch(() => false);
		});
	}).then((result) => gate.refresh().then(() => result));
}

function findSpeedtestButton(scopeRoot, sectionId, download) {
	const option = download ? '_download_speedtest' : '_connect_speedtest';
	const id = 'cbid.steer.%s.%s'.format(sectionId, option);
	return scopeRoot?.querySelector?.('output[for="%s"] button'.format(id)) ||
		document.querySelector('output[for="%s"] button'.format(id));
}

function runBatchSpeedtest(sectionIds, download, button, gate, scopeRoot) {
	return gate.allow().then((allowed) => {
		if (!allowed) return false;
		const title = download ? _('Batch download test') : _('Batch connection test');
		const batchButtons = Array.from((scopeRoot || document).querySelectorAll('.steer-speedtest-batch button'));
		let cursor = 0;
		let completed = 0;
		let succeeded = 0;
		batchButtons.forEach((candidate) => { candidate.disabled = true; });
		button.textContent = '%s · 0/%d'.format(title, sectionIds.length);

		const worker = async function() {
			while (cursor < sectionIds.length) {
				const sectionId = sectionIds[cursor++];
				if (await runSpeedtest(sectionId, download, findSpeedtestButton(scopeRoot, sectionId, download), gate, false, ''))
					succeeded++;
				completed++;
				button.textContent = '%s · %d/%d'.format(title, completed, sectionIds.length);
			}
		};

		const workers = [];
		for (let i = 0; i < Math.min(4, sectionIds.length); i++)
			workers.push(worker());
		return Promise.all(workers).then(() => {
			button.textContent = '%s · %d/%d'.format(title, succeeded, sectionIds.length);
			button.title = _('%d/%d succeeded; click to test again.').format(succeeded, sectionIds.length);
			batchButtons.forEach((candidate) => { candidate.disabled = false; });
		});
	}).then((result) => gate.refresh().then(() => {
		if (nodeDisplaySortState().mode == (download ? 'download' : 'connect')) window.location.reload();
		return result;
	}));
}

function renderBatchSpeedtests(sectionIds, gate, scopeRootResolver) {
	if (!sectionIds.length)
		return null;
	const connect = E('button', {
		'type': 'button', 'class': 'cbi-button cbi-button-action',
		'click': function(ev) { return runBatchSpeedtest(sectionIds, false, ev.currentTarget, gate, scopeRootResolver?.()); }
	}, _('Batch connection test'));
	const download = E('button', {
		'type': 'button', 'class': 'cbi-button cbi-button-action',
		'click': function(ev) { return runBatchSpeedtest(sectionIds, true, ev.currentTarget, gate, scopeRootResolver?.()); }
	}, _('Batch download test'));
	gate.bind(connect, _('Batch connection test'));
	gate.bind(download, _('Batch download test'));
	return E('div', { 'class': 'steer-speedtest-batch steer-btn-group' }, [ connect, download ]);
}

function nodeExportDisabledReason(node, allowed) {
	if (!allowed)
		return _('Your session does not have permission to export Nodes.');
	if (node?.type == 'tor')
		return _('Tor Nodes do not have a share-link format.');
	if (node?.type == 'ssh' && !node?.password)
		return _('SSH Nodes that only use a private key cannot be exported as share links.');
	return '';
}

function showNodeExportDialog(sectionId, name) {
	const content = E('div', {}, E('p', { 'class': 'spinning' }, _('Generating the Node share link…')));
	ui.showModal(_('Export Node link'), [
		E('p', { 'class': 'alert-message warning' }, _('Share links contain the complete Node credentials. Store and share them only through trusted channels.')),
		content,
		E('div', { 'class': 'right' }, E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, _('Close')))
	]);
	return steer.exportNode(sectionId).then((result) => {
		if (result?.ok === false || !result?.uri)
			throw new Error(steer.rpcErrorText(result));
		const input = E('textarea', {
			'class': 'cbi-input-textarea steer-machine-input', 'rows': 5, 'readonly': true,
			'autocomplete': 'off', 'autocapitalize': 'off', 'spellcheck': 'false'
		});
		input.value = result.uri;
		const copy = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-positive',
			'click': function() {
				if (window.navigator?.clipboard?.writeText) {
					return window.navigator.clipboard.writeText(input.value).then(() => {
						ui.addNotification(_('Node link copied'), E('p', {}, _('The Node share link was copied to the clipboard.')), 'info');
					}).catch(() => {
						input.focus();
						input.select();
						ui.addNotification(_('Copy Node link'), E('p', {}, _('Automatic copy failed. Copy the selected link manually.')), 'warning');
					});
				}
				input.focus();
				input.select();
				ui.addNotification(_('Copy Node link'), E('p', {}, _('Automatic copy is unavailable. Copy the selected link manually.')), 'warning');
			}
		}, _('Copy link'));
		content.replaceChildren(E('div', {}, [
			E('p', {}, name || _('Unnamed')),
			input,
			E('div', { 'class': 'right', 'style': 'margin-top:.65rem;' }, copy)
		]));
	}).catch((error) => {
		content.replaceChildren(E('p', { 'class': 'alert-message danger' }, String(error)));
	});
}

function decorateNodeExportOption(option, allowed) {
	const renderWidget = option.renderWidget;
	option.renderWidget = function(sectionId, optionIndex, cfgvalue) {
		const widget = typeof(renderWidget) == 'function'
			? renderWidget.call(this, sectionId, optionIndex, cfgvalue)
			: E('button', { 'class': 'cbi-button cbi-button-action', 'type': 'button' }, this.inputtitle || _('Export link'));
		const button = widget?.matches?.('button') ? widget : widget?.querySelector?.('button');
		const reason = nodeExportDisabledReason(uci.get('steer', sectionId), allowed);
		if (button && reason) {
			button.disabled = true;
			button.title = reason;
		}
		return widget;
	};
}

function writeUCINode(sectionId, values) {
	Object.keys(values || {}).filter((option) => option != 'id').forEach((option) => {
		let value = values[option];
		if (value == null || value === '' || (Array.isArray(value) && !value.length))
			return;
		if (typeof(value) == 'boolean')
			value = value ? '1' : '0';
		else if (typeof(value) == 'number')
			value = String(value);
		else if (Array.isArray(value))
			value = value.map(String);
		uci.set('steer', sectionId, option, value);
	});
}

function hasCredentials(node) {
	return [ 'uuid', 'username', 'password', 'private_key', 'obfs_password' ].some((field) => {
		const value = node?.[field];
		return Array.isArray(value) ? value.length > 0 : value != null && String(value) != '';
	});
}

function previewFacts(node) {
	const values = [
		[ _('Protocol'), protocolLabel(node.type) ],
		[ _('Server'), node.server || '—' ],
		[ _('Port'), node.server_port || '—' ]
	];
	values.push([ _('Credentials'), hasCredentials(node) ? _('Present; hidden from preview') : _('None') ]);
	if (node.server_ports?.length)
		values.push([ _('Port hopping ranges'), node.server_ports.join(', ') ]);
	if (node.tls_server_name)
		values.push([ _('TLS server name'), node.tls_server_name ]);
	if (node.flow)
		values.push([ _('Flow'), node.flow ]);
	if (node.packet_encoding)
		values.push([ _('UDP packet encoding'), node.packet_encoding ]);
	if (node.utls_fingerprint)
		values.push([ _('uTLS fingerprint'), node.utls_fingerprint ]);
	if (node.reality_public_key)
		values.push([ _('REALITY parameters'), _('Present; hidden from preview') ]);
	if (node.obfs_type)
		values.push([ _('Obfuscation'), node.obfs_type ]);
	if (node.hop_interval)
		values.push([ _('Port hopping interval'), node.hop_interval ]);
	if (node.up_mbps)
		values.push([ _('Upload Mbps'), node.up_mbps ]);
	if (node.down_mbps)
		values.push([ _('Download Mbps'), node.down_mbps ]);
	values.push([ _('Certificate verification'), enabledFlag(node.insecure) ? _('Disabled') : _('Enabled') ]);
	return values;
}

function renderImportPreview(node, index, nameInput) {
	return E('article', { 'class': 'steer-test-card steer-import-node' }, [
		E('h5', {}, _('%d. %s').format(index + 1, node.name || node.id || _('Unnamed node'))),
		nameInput ? E('div', { 'class': 'cbi-value' }, [
			E('label', { 'class': 'cbi-value-title' }, _('Name')),
			E('div', { 'class': 'cbi-value-field' }, nameInput)
		]) : '',
		E('dl', { 'class': 'steer-status__facts' }, previewFacts(node).map((fact) =>
			E('div', {}, [ E('dt', {}, fact[0]), E('dd', {}, String(fact[1])) ])))
	]);
}

function showImportDialog() {
	const input = E('textarea', {
		'class': 'cbi-input-textarea steer-machine-input',
		'rows': 5,
		'autocomplete': 'off',
		'autocapitalize': 'off',
		'autocorrect': 'off',
		'spellcheck': 'false',
		'placeholder': 'vless://…  vmess://…  ss://…  hysteria2://…  tuic://…  trojan://…'
	});
	const preview = E('div', { 'class': 'steer-import-preview' });

	const review = function(ev) {
		ev.preventDefault();
		preview.replaceChildren(E('p', { 'class': 'spinning' }, _('Parsing and validating nodes…')));
		return steer.importNodes(input.value).then((parsed) => {
			const nodes = parsed?.nodes || [];
			if (!nodes.length)
				throw new Error(parsed?.ok === false ? steer.rpcErrorText(parsed) : _('No valid node was returned.'));
			input.value = '';
			const nameInput = nodes.length == 1 ? E('input', {
				'class': 'cbi-input-text', 'value': nodes[0].name || '', 'autocomplete': 'off'
			}) : null;
			const skippedReasons = (parsed?.skipped_reasons || []).slice(0, 3);
			const save = function(saveEvent) {
				saveEvent.preventDefault();
				if (nameInput)
					nodes[0].name = nameInput.value.trim() || nodes[0].name;
				nodes.forEach((node) => {
					const id = steer.nextSectionID('nodes');
					uci.add('steer', 'node', id);
					writeUCINode(id, node);
				});
				saveEvent.currentTarget.disabled = true;
				return uci.save().then(() => {
					ui.hideModal();
					window.location.href = L.url('admin/services/steer/nodes');
				}).catch((error) => {
					saveEvent.currentTarget.disabled = false;
					ui.addNotification(_('Node import failed'), E('p', {}, String(error)), 'danger');
				});
			};
			preview.replaceChildren(E('div', {}, [
				E('h4', {}, _('%d node(s) ready to import').format(nodes.length)),
				E('p', {}, _('Review every node below. Credentials are reported only as present or absent and their contents stay hidden.')),
				parsed.skipped ? E('div', { 'class': 'alert-message warning' }, [
					E('p', {}, _('%d invalid node(s) were skipped; the complete valid batch is listed below.').format(parsed.skipped)),
					skippedReasons.length ? E('ul', {}, skippedReasons.map((reason) => E('li', {}, reason.detail))) : ''
				]) : '',
				E('div', { 'class': 'steer-test-grid' }, nodes.map((node, index) => renderImportPreview(node, index, nameInput))),
				E('div', { 'class': 'right' }, E('button', {
					'type': 'button', 'class': 'cbi-button cbi-button-positive', click: save
				}, _('Import into pending configuration')))
			]));
		}).catch((error) => {
			preview.replaceChildren(E('div', { 'class': 'alert-message danger' }, String(error)));
		});
	};

	ui.showModal(_('Import nodes'), [
		E('p', {}, _('Paste one node link per line, or paste a Base64 subscription document. You can preview the parsed nodes before adding them.')),
		input,
		preview,
		E('div', { 'class': 'right', 'style': 'margin-top:.65rem;' }, [
			E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')),
			' ',
			E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-action', 'click': review }, _('Parse and preview'))
		])
	]);
	input.focus?.();
}

function subscriptionNodeActionLabel(action) {
	return steer.uiSpecLabel(uiSpec.subscription_nodes?.actions?.[action]?.label);
}

function updateNoticeText(status) {
	if (status?.mode == 'policy') {
		return _('Policy subscription synced: %d node(s), %d route(s), %d rule-set(s), %d rule(s). Apply Saved configuration to activate changes.').format(
			status?.current || 0, status?.route_count || 0, status?.rule_set_count || 0, status?.rule_count || 0);
	}
	return _('Subscription nodes updated. The running configuration was not changed. Removed unreferenced nodes were deleted automatically; nodes still used by Routes were kept and should be unreferenced soon. Added %d, current %d, unavailable %d, skipped %d.').format(
		status?.added || 0, status?.current || 0, (status?.stale || []).length, status?.skipped || 0);
}

function lightweightNodeEndpoint(node) {
	if (!node?.server)
		return node?.type == 'tor' ? _('Local') : '—';
	return node.server_port ? '%s:%s'.format(node.server, node.server_port) : node.server;
}

function copySubscriptionNode(entry, button) {
	const title = subscriptionNodeActionLabel('copy_to_manual');
	const copy = entry.node?.[uiSpec.subscription_nodes?.manual_copy_field || 'manual_copy'];
	if (copy == null || typeof(copy) != 'object' || Array.isArray(copy)) {
		ui.addNotification(title, E('p', {}, steer.rpcErrorText(null)), 'danger');
		return Promise.resolve(false);
	}
	const sectionId = steer.nextSectionID('nodes');
	let added = false;
	button.disabled = true;
	return Promise.resolve().then(() => {
		uci.add('steer', 'node', sectionId);
		added = true;
		writeUCINode(sectionId, copy);
		return uci.save();
	}).then(() => {
		const query = new URLSearchParams({ 'steer-focus': 'node:%s:name'.format(sectionId) });
		window.location.href = L.url('admin/services/steer/nodes') + '?' + query.toString();
		return true;
	}).catch((error) => {
		if (added) uci.remove('steer', sectionId);
		button.disabled = false;
		ui.addNotification(title, E('p', {}, String(error)), 'danger');
		return false;
	});
}

function cleanSubscriptionNode(subscriptionId, nodeId, button, gate, savedReferences, refresh) {
	const blockers = steer.subscriptionNodeCleanBlockers(nodeId, savedReferences);
	if (blockers.length) {
		ui.addNotification(_('Subscription node removal failed'), E('div', {}, [
			E('p', {}, steer.subscriptionStillReferencedText(blockers)),
			E('ul', {}, blockers.filter((route) => uci.get('steer', route.id)).map((route) => E('li', {}, [
				E('span', {}, '%s %s'.format(_('Route'), routeLabel(uci.get('steer', route.id)))),
				E('button', {
					'type': 'button', 'class': 'btn cbi-button-action',
					'click': () => steer.focusIssue({ object_type: 'route', object_id: route.id, option: 'node' })
				}, _('Go to reference'))
			])))
		]), 'danger');
		return Promise.resolve(null);
	}
	return gate.blockedReason('', 'subscription_clean').then((reason) => {
		if (reason) {
			ui.addNotification(_('Subscription inventory is locked'), E('p', {}, reason), 'warning');
			return null;
		}
		button.disabled = true;
		button.classList?.add?.('spinning');
		return Promise.resolve(steer.cleanSubscription(subscriptionId, nodeId)).then((result) => {
			if (result?.ok === true)
				ui.addNotification(null, E('p', {}, steer.subscriptionNodeText('cleaned')), 'info');
			else
				ui.addNotification(_('Subscription node removal failed'), E('p', {}, steer.subscriptionErrorText(result)), 'danger');
			return result;
		}, (error) => {
			ui.addNotification(_('Subscription node removal failed'), E('p', {}, steer.subscriptionErrorText(error)), 'danger');
			return error;
		}).then((result) => refresh().then(() => result));
	});
}

function renderSubscriptionNodeProbe(entry, download, probeResults, gate) {
	const sectionId = entry.id;
	const kind = download ? 'download' : 'connect';
	const option = download ? '_download_speedtest' : '_connect_speedtest';
	const disabledReason = entry.enabled ? '' : _('Disabled Nodes cannot be tested. Enable this Node first.');
	const output = E('small', { 'class': 'steer-probe-latest' });
	renderLatestProbe(output, findLatestProbe(probeResults, 'nodes', sectionId, kind));
	const button = E('button', {
		'class': 'cbi-button cbi-button-action',
		'type': 'button',
		'click': function() { return runSpeedtest(sectionId, download, button, gate, true, disabledReason); }
	}, _('Test'));
	button._steerProbeOutput = output;
	button._steerProbeScope = 'nodes';
	button._steerProbeObjectID = sectionId;
	button._steerProbeKind = kind;
	button._steerProbeDisabledReason = disabledReason;
	gate.bind(button, _('Test'), disabledReason);
	return E('output', { 'for': 'cbid.steer.%s.%s'.format(sectionId, option) },
		E('div', { 'class': 'steer-probe-action' }, [ button, output ]));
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

const nodesView = view.extend({
	load: function() {
		return Promise.all([
			uci.load('steer'),
			L.resolveDefault(callSubNodes(''), {}),
			L.resolveDefault(steer.subscriptions(), {}),
			L.resolveDefault(uci.changes(), {}),
			L.resolveDefault(steer.probeResults(), { latest_results: [] }),
			steer.permissions([
				'subscription_update', 'subscription_clean', 'subscription_node_set',
				'node_speedtest', 'route_speedtest', 'node_import', 'node_export'
			], true)
		]);
	},

	render: function([ , initialSubNodes, initialSubStatuses, initialChanges, initialProbes, permissions ]) {
		steer.loadStyle(this);
		const perms = permissions || {};
		const probeResults = initialProbes || { latest_results: [] };
		const displaySort = nodeDisplaySortState();
		const nodeProbeGate = probeOperationGate(initialChanges, perms.node_speedtest === true);
		const routeProbeGate = probeOperationGate(initialChanges, perms.route_speedtest === true);
		const inventoryGate = subscriptionOperationGate(perms);

		const m = new form.Map('steer', '');
		const nodes = uci.sections('steer', 'node') || [];
		const routes = uci.sections('steer', 'route') || [];
		const subscriptions = uci.sections('steer', 'subscription') || [];

		let currentSubNodes = initialSubNodes || {};
		let currentSubStatuses = initialSubStatuses || {};
		const subNodes = [];
		(currentSubNodes?.subscriptions || []).forEach((sub) => {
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
			if (isSystemRoute(sid)) return;
			uci.set('steer', sid, 'kind', value || 'single');
		};
		o.remove = function(sid) {
			if (isSystemRoute(sid)) return;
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
										'type': 'button', 'class': 'cbi-button', 'title': _('Move up'),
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
										'type': 'button', 'class': 'cbi-button', 'title': _('Move down'),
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
										'type': 'button', 'class': 'cbi-button cbi-button-negative', 'title': _('Remove'),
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
					const optionChildren = [ E('option', { 'value': '' }, addSpec.placeholder) ];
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
								'type': 'button', 'class': 'btn cbi-button-action',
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

		o = rSec.option(form.Button, '_route_connect_test', _('Connection test'));
		o.depends('kind', 'single');
		o.editable = true;
		o.inputtitle = _('Test');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(ev, sectionId) { return runRouteSpeedtest(sectionId, false, ev.currentTarget, routeProbeGate); };
		decorateProbeOption(o, 'routes', 'connect', probeResults, routeProbeDisabledReason);

		o = rSec.option(form.Button, '_route_download_test', _('Download test'));
		o.depends('kind', 'single');
		o.editable = true;
		o.inputtitle = _('Test');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(ev, sectionId) { return runRouteSpeedtest(sectionId, true, ev.currentTarget, routeProbeGate); };
		decorateProbeOption(o, 'routes', 'download', probeResults, routeProbeDisabledReason);

		// 2. Subscriptions (订阅源)
		const subSec = m.section(form.GridSection, 'subscription', _('Subscriptions'));
		steer.configureNamedSection(subSec, steer.creationDefaults('subscriptions'));
		steer.configureOrdering(subSec, 'subscriptions');
		const rawSubRemove = subSec.handleRemove;
		subSec.handleRemove = function(sectionId, ev) {
			steer.pruneSubscriptionPolicyObjects(sectionId);
			return rawSubRemove.call(this, sectionId, ev);
		};
		steer.configureRemovalGuard(subSec,
			(sectionId) => steer.collectionReferences('subscriptions', sectionId, currentSubNodes),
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

		o = subSec.option(form.ListValue, 'mode', _('Subscription mode'));
		(uiSpec.subscription_modes || []).forEach((item) => o.value(item.value, steer.uiSpecLabel(item.label)));
		o.default = 'nodes';
		o.rmempty = true;
		o.textvalue = function(sid) {
			const mode = uci.get('steer', sid, 'mode') || 'nodes';
			const choice = (uiSpec.subscription_modes || []).find((item) => item.value == mode);
			return choice ? steer.uiSpecLabel(choice.label) : mode;
		};
		o.write = function(sectionId, value) {
			const prev = uci.get('steer', sectionId, 'mode') || 'nodes';
			if (!value || value == 'nodes') {
				uci.unset('steer', sectionId, 'mode');
				if (prev == 'policy')
					steer.pruneSubscriptionPolicyObjects(sectionId);
			}
			else {
				uci.set('steer', sectionId, 'mode', value);
			}
		};

		o = subSec.option(form.Value, 'update_interval', _('Update Interval'));
		o.default = uiSpec.subscription_update_interval_default;
		o.placeholder = uiSpec.subscription_update_interval_default;
		o.validate = (_sectionId, value) => steer.validateInput('positive_duration', value);
		o.rmempty = true;

		let refreshSubNodesPanel = () => Promise.resolve();

		o = subSec.option(form.Button, '_refresh', _('Actions'));
		o.inputtitle = _('Update Now');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(_ev, sectionId) {
			const isPolicy = uci.get('steer', sectionId, 'mode') == 'policy';
			return L.resolveDefault(callSubUpdate(sectionId), {}).then((res) => {
				if (res?.ok) {
					const status = (res.subscriptions || []).find((item) => item.id == sectionId) || {};
					ui.addNotification(null, E('p', {}, updateNoticeText(status)), (status.stale || []).length ? 'warning' : 'info');
					if (isPolicy || status.mode == 'policy') {
						window.setTimeout(() => window.location.reload(), 600);
						return;
					}
					return refreshSubNodesPanel();
				}
				ui.addNotification(null, E('p', {}, steer.subscriptionErrorText(res)), 'danger');
			});
		};

		// 3. Proxy Nodes (手动代理节点)
		const nSec = m.section(form.GridSection, 'node', _('Proxy Nodes'));
		steer.configureNamedSection(nSec, steer.creationDefaults('nodes'));
		steer.configureOrdering(nSec, 'nodes', { disabledReason: displaySort.mode == 'default' ? '' : _('Order') });
		steer.configureRemovalGuard(nSec, (sectionId) => steer.collectionReferences('nodes', sectionId),
			_('Node is still referenced'));
		nSec.addremove = true;
		nSec.nodescriptions = true;
		const configuredNodeSections = nSec.cfgsections;
		nSec.cfgsections = function() {
			return sortNodeSectionIDs(configuredNodeSections.call(this), displaySort.mode, displaySort.direction, probeResults);
		};
		nSec.handleSort = function() {};

		o = nSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = nSec.option(form.Button, '_connect_speedtest', _('Connection test'));
		o.editable = true;
		o.inputtitle = _('Test');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(ev, sectionId) { return runSpeedtest(sectionId, false, ev.currentTarget, nodeProbeGate); };
		decorateProbeOption(o, 'nodes', 'connect', probeResults, nodeProbeDisabledReason);

		o = nSec.option(form.Button, '_download_speedtest', _('Download test'));
		o.editable = true;
		o.inputtitle = _('Test');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(ev, sectionId) { return runSpeedtest(sectionId, true, ev.currentTarget, nodeProbeGate); };
		decorateProbeOption(o, 'nodes', 'download', probeResults, nodeProbeDisabledReason);

		o = nSec.option(form.Button, '_export_link', _('Share link'));
		o.editable = true;
		o.inputtitle = _('Export link');
		o.inputstyle = 'action';
		o.write = function() {};
		o.remove = function() {};
		o.onclick = function(_ev, sectionId) {
			const reason = nodeExportDisabledReason(uci.get('steer', sectionId), perms.node_export === true);
			if (reason) {
				ui.addNotification(_('Node export is unavailable'), E('p', {}, reason), 'warning');
				return;
			}
			return showNodeExportDialog(sectionId, uci.get('steer', sectionId, 'name'));
		};
		decorateNodeExportOption(o, perms.node_export === true);

		o = nSec.option(form.Value, 'name', _('Name'));
		o.rmempty = true;
		o.optional = true;
		o.modalonly = true;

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

		// Subscription Nodes panel (lightweight read-only table, matching macOS subscription node groups)
		let activeSubId = subscriptions[0]?.['.name'] || currentSubNodes?.subscriptions?.[0]?.id || '';
		const subPanelHost = E('div', { 'class': 'steer-sub-nodes-host' });
		let currentProbes = probeResults;

		const renderSubNodesPanel = () => {
			if (!subscriptions.length && !(currentSubNodes?.subscriptions || []).length) {
				subPanelHost.replaceChildren();
				return;
			}
			const subLists = {};
			(currentSubNodes?.subscriptions || []).forEach((s) => { subLists[s.id] = s.nodes || []; });
			const groups = subscriptions.map((s) => ({
				id: s['.name'],
				label: s.name || _('Unnamed'),
				count: (subLists[s['.name']] || []).length
			}));
			if (!groups.some((g) => g.id == activeSubId))
				activeSubId = groups[0]?.id || '';

			if (!groups.length) {
				subPanelHost.replaceChildren();
				return;
			}

			const subStatus = (currentSubStatuses?.subscriptions || []).find((s) => s.id == activeSubId);
			const rawEntries = (subLists[activeSubId] || []).map((n) => ({
				id: n.id,
				name: n.name,
				type: n.type,
				server: n.server,
				server_port: n.server_port,
				enabled: enabledFlag(n.enabled),
				group: activeSubId,
				stale: n.pinned_stale === true,
				node: n
			}));
			const sortedIds = sortNodeSectionIDs(rawEntries.map((e) => e.id), displaySort.mode, displaySort.direction, currentProbes);
			const entryById = Object.fromEntries(rawEntries.map((e) => [ e.id, e ]));
			const enabledSubIds = rawEntries.filter((e) => e.enabled).map((e) => e.id);

			const nav = E('nav', { 'class': 'steer-node-groups', 'aria-label': _('Subscription nodes') }, groups.map((g) => E('button', {
				'type': 'button',
				'class': 'steer-node-groups__item' + (g.id == activeSubId ? ' is-active' : ''),
				'click': () => {
					activeSubId = g.id;
					renderSubNodesPanel();
				}
			}, [ E('span', {}, g.label), E('strong', {}, String(g.count)) ])));

			const batchBtns = renderBatchSpeedtests(enabledSubIds, nodeProbeGate, () => subPanelHost);
			const statusText = subStatus
				? _('%d current / %d unavailable / %d skipped').format(subStatus.current || 0, (subStatus.stale || []).length, subStatus.skipped || 0)
				: '';
			const lastText = subStatus?.last_success
				? '%s: %s'.format(_('Last update'), new Date(subStatus.last_success).toLocaleString())
				: '';

			const rows = sortedIds.map((id) => {
				const entry = entryById[id];
				const exportReason = nodeExportDisabledReason(entry.node, perms.node_export === true);
				const exportBtn = E('button', {
					'type': 'button', 'class': 'cbi-button cbi-button-action',
					'disabled': exportReason ? true : null, 'title': exportReason,
					'click': () => showNodeExportDialog(entry.id, entry.name)
				}, _('Export link'));
				const toggleBtn = E('button', {
					'type': 'button', 'class': 'cbi-button cbi-button-action',
					'click': () => inventoryGate.blockedReason('', 'subscription_node_set').then((reason) => {
						if (reason) {
							ui.addNotification(_('Subscription inventory is locked'), E('p', {}, reason), 'warning');
							return;
						}
						toggleBtn.disabled = true;
						toggleBtn.classList?.add?.('spinning');
						return Promise.resolve(steer.setSubscriptionNodeEnabled(entry.group, entry.id, !entry.enabled)).then((res) => {
							if (!subscriptionInventoryAvailable(res))
								ui.addNotification(_('Subscription node change failed'), E('p', {}, steer.subscriptionErrorText(res)), 'danger');
							return refreshSubNodesPanel(res);
						});
					})
				}, subscriptionNodeActionLabel(entry.enabled ? 'disable' : 'enable'));
				inventoryGate.bind(toggleBtn, '', 'subscription_node_set');

				const copyReason = perms.uci_write === true ? '' : _('You do not have permission to change Steer.');
				const copyBtn = E('button', {
					'type': 'button', 'class': 'cbi-button cbi-button-add',
					'disabled': copyReason ? true : null, 'title': copyReason,
					'click': () => copyReason ? null : copySubscriptionNode(entry, copyBtn)
				}, subscriptionNodeActionLabel('copy_to_manual'));

				const actions = [ toggleBtn, ' ', copyBtn ];
				if (entry.stale) {
					const savedRefs = subStatus?.stale?.find((n) => n.id == entry.id)?.referenced_by || [];
					const cleanBtn = E('button', {
						'type': 'button', 'class': 'cbi-button cbi-button-negative',
						'click': () => cleanSubscriptionNode(entry.group, entry.id, cleanBtn, inventoryGate, savedRefs, refreshSubNodesPanel)
					}, subscriptionNodeActionLabel('clean'));
					inventoryGate.bind(cleanBtn, '', 'subscription_clean');
					actions.push(' ', cleanBtn);
				}

				return E('tr', { 'class': 'tr cbi-section-table-row', 'data-sid': entry.id }, [
					E('td', { 'data-title': _('Enabled') }, [
						entry.enabled ? _('Enabled') : _('Disabled'),
						entry.stale ? E('small', { 'class': 'steer-node-stale' }, steer.subscriptionNodeText('stale_marker')) : ''
					]),
					E('td', { 'data-title': _('Name') }, E('strong', {}, entry.name || _('Unnamed'))),
					E('td', { 'data-title': _('Protocol') }, protocolLabel(entry.type)),
					E('td', { 'data-title': _('Server'), 'class': 'steer-mono' }, lightweightNodeEndpoint(entry)),
					E('td', { 'data-title': _('Connection test') }, renderSubscriptionNodeProbe(entry, false, currentProbes, nodeProbeGate)),
					E('td', { 'data-title': _('Download test') }, renderSubscriptionNodeProbe(entry, true, currentProbes, nodeProbeGate)),
					E('td', { 'data-title': _('Share link') }, exportBtn),
					E('td', { 'data-title': _('Action') }, E('div', { 'class': 'steer-btn-group' }, actions))
				]);
			});

			const tableEl = rows.length ? E('div', { 'class': 'table-responsive' }, [
				E('table', { 'class': 'table cbi-section-table' }, [
					E('thead', {}, E('tr', { 'class': 'tr cbi-section-table-titles' }, [
						E('th', {}, _('Enabled')),
						E('th', {}, _('Name')),
						E('th', {}, _('Protocol')),
						E('th', {}, _('Server')),
						E('th', { 'data-widget': '_connect_speedtest' }, _('Connection test')),
						E('th', { 'data-widget': '_download_speedtest' }, _('Download test')),
						E('th', {}, _('Share link')),
						E('th', { 'class': 'cbi-section-actions' }, _('Action'))
					])),
					E('tbody', {}, rows)
				])
			]) : E('p', { 'class': 'steer-muted' }, steer.subscriptionNodeText('empty_group'));

			const panel = E('section', { 'class': 'steer-panel' }, [
				E('div', { 'class': 'steer-panel__head' }, [
					E('span', { 'class': 'steer-panel__title' }, _('Subscription nodes')),
					batchBtns || ''
				]),
				nav,
				E('div', { 'class': 'steer-sub-meta' }, [
					E('span', {}, steer.subscriptionNodeText('read_only_note')),
					(lastText || statusText) ? E('span', { 'class': 'steer-mono' }, [ lastText, statusText ].filter(Boolean).join(' · ')) : ''
				]),
				tableEl
			]);
			decorateNodeSortHeaders(panel, { orderHeader: false });
			subPanelHost.replaceChildren(panel);
		};

		refreshSubNodesPanel = (nextInventory) => {
			return Promise.all([
				subscriptionInventoryAvailable(nextInventory) ? nextInventory : L.resolveDefault(callSubNodes(''), {}),
				L.resolveDefault(steer.subscriptions(), {}),
				L.resolveDefault(steer.probeResults(), { latest_results: [] })
			]).then(([ inv, statuses, probes ]) => {
				if (inv) currentSubNodes = inv;
				if (statuses) currentSubStatuses = statuses;
				if (probes) currentProbes = probes;
				renderSubNodesPanel();
			});
		};

		const canImport = perms.node_import === true && perms.uci_write === true;
		const enabledManualIds = nodes.filter((n) => n.enabled != '0').map((n) => n['.name']);
		const importBtn = E('button', {
			'type': 'button',
			'class': 'cbi-button cbi-button-add',
			'disabled': canImport ? null : true,
			'title': canImport ? '' : _('Your session does not have permission to import Nodes.'),
			'click': (ev) => {
				ev.preventDefault();
				if (!canImport) {
					ui.addNotification(_('Node import is not permitted'), E('p', {}, _('Your session does not have permission to import Nodes.')), 'warning');
					return;
				}
				showImportDialog();
			}
		}, _('Import nodes'));

		return m.render().then((formNode) =>
			steer.focusSection(rSec, 'route')
				.then((focused) => focused || steer.focusSection(subSec, 'subscription'))
				.then((focused) => focused || steer.focusSection(nSec, 'node'))
				.then(() => {
					const nodeSectionEl = formNode?.querySelector?.('#cbi-steer-node') || formNode;
					decorateNodeSortHeaders(nodeSectionEl);
					nodeProbeGate.bindForm(nodeSectionEl);
					routeProbeGate.bindForm(formNode?.querySelector?.('#cbi-steer-route') || formNode);

					const manualBatch = renderBatchSpeedtests(enabledManualIds, nodeProbeGate, () => nodeSectionEl);
					const header = E('div', { 'class': 'steer-header' }, [
						E('div', { 'class': 'steer-header__title' }, [
							E('span', { 'class': 'steer-header__name' }, _('Nodes & Routes'))
						]),
						E('div', { 'class': 'steer-header__actions steer-btn-group' }, [
							importBtn,
							manualBatch || ''
						].filter(Boolean))
					]);

					renderSubNodesPanel();
					return E('div', { 'class': 'steer-page steer-form-page' }, [
						header,
						formNode,
						subPanelHost
					]);
				})
		);
	},

	handleSaveApply: function(ev, mode) {
		return steer.apply(this, ev, mode);
	}
});

nodesView.nodeProbeMetric = nodeProbeMetric;
nodesView.sortNodeSectionIDs = sortNodeSectionIDs;
nodesView.nextNodeDisplaySort = nextNodeDisplaySort;
nodesView.decorateNodeSortHeaders = decorateNodeSortHeaders;

return nodesView;
