/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require view';
'require poll';
'require dom';
'require rpc';
'require steer as steer';

const callTelemetry = rpc.declare({ object: 'luci.steer', method: 'telemetry', expect: { '': {} } });
const callCloseConnection = rpc.declare({ object: 'luci.steer', method: 'close_connection', params: [ 'id' ], expect: { '': {} } });
const callLogs = rpc.declare({ object: 'luci.steer', method: 'logs', expect: { '': {} } });

function fetchTelemetry() {
	return L.resolveDefault(callTelemetry(), {});
}

function requestCloseConnection(id) {
	return L.resolveDefault(callCloseConnection(id || ''), {});
}

function formatBytes(bytes) {
	const v = Number(bytes) || 0;
	if (v >= 1073741824) return (v / 1073741824).toFixed(2) + ' GB';
	if (v >= 1048576) return (v / 1048576).toFixed(1) + ' MB';
	if (v >= 1024) return (v / 1024).toFixed(1) + ' KB';
	return v + ' B';
}

return view.extend({
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	load: function() {
		return Promise.all([
			fetchTelemetry(),
			L.resolveDefault(callLogs(), {})
		]);
	},

	render: function([ initial, initialLogs ]) {
		steer.loadStyle();

		const state = {
			subtab: 'connections',
			filter: '',
			logFilter: '',
			selectedId: null,
			lastSnap: initial || {},
			rawLogs: String(initialLogs?.logs || (Array.isArray(initialLogs?.lines) ? initialLogs.lines.join('\n') : ''))
		};

		const tbody = E('tbody');
		const inspector = E('div', { 'class': 'steer-inspector' });
		const logBox = E('pre', { 'class': 'steer-log-box' }, state.rawLogs || _('No log entries available.'));

		const searchInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': _('Filter host, source IP, rule, or outbound...')
		});
		searchInput.addEventListener('input', () => {
			state.filter = searchInput.value.trim().toLowerCase();
			renderConnections();
		});

		const logSearchInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': _('Filter log lines...')
		});
		logSearchInput.addEventListener('input', () => {
			state.logFilter = logSearchInput.value.trim().toLowerCase();
			renderLogs();
		});

		const renderLogs = () => {
			const lines = state.rawLogs ? state.rawLogs.split('\n') : [];
			const q = state.logFilter;
			const filtered = q ? lines.filter((l) => l.toLowerCase().indexOf(q) >= 0) : lines;
			logBox.textContent = filtered.length ? filtered.join('\n') : _('No matching log lines.');
		};

		const renderInspector = (conn) => {
			if (!conn) {
				dom.content(inspector, [ E('div', { 'class': 'steer-muted' }, _('Select a connection to inspect details')) ]);
				return;
			}
			const target = conn.destination_port ? `${conn.host || conn.destination_ip}:${conn.destination_port}` : (conn.host || conn.destination_ip);
			dom.content(inspector, [
				E('div', { 'class': 'steer-subtle' }, _('Connection Details')),
				E('div', { 'class': 'steer-inspector__title steer-mono' }, target),
				E('dl', { 'class': 'steer-inspector__dl' }, [
					E('dt', {}, _('Protocol')), E('dd', { 'class': 'steer-mono' }, conn.network || '—'),
					E('dt', {}, _('Source IP')), E('dd', { 'class': 'steer-mono' }, conn.source_ip || '—'),
					E('dt', {}, _('Matched Rule')), E('dd', { 'class': 'steer-mono' }, `${conn.rule || '—'} ${conn.rule_payload || ''}`.trim()),
					E('dt', {}, _('Outbound Chain')), E('dd', { 'class': 'steer-mono' }, (conn.chains || []).join(' → ') || '—'),
					E('dt', {}, _('Traffic')), E('dd', { 'class': 'steer-mono' }, `↓ ${formatBytes(conn.download)} / ↑ ${formatBytes(conn.upload)}`)
				]),
				E('button', {
					'class': 'cbi-button cbi-button-remove',
					'style': 'width:100%;',
					'click': () => requestCloseConnection(conn.id).then(() => fetchTelemetry()).then(applySnapshot)
				}, _('Close Connection'))
			]);
		};

		const renderConnections = () => {
			const conns = Array.isArray(state.lastSnap?.connections) ? state.lastSnap.connections : [];
			const q = state.filter;
			const filtered = conns.filter((c) => {
				if (!q) return true;
				const hay = [ c.host, c.destination_ip, c.source_ip, c.rule, c.rule_payload, ...(c.chains || []) ].join(' ').toLowerCase();
				return hay.indexOf(q) >= 0;
			});
			const rows = filtered.map((c) => {
				const target = c.destination_port ? `${c.host || c.destination_ip}:${c.destination_port}` : (c.host || c.destination_ip);
				return E('tr', {
					'class': 'tr steer-conn-row' + (state.selectedId === c.id ? ' is-selected' : ''),
					'click': () => {
						state.selectedId = c.id;
						renderConnections();
						renderInspector(c);
					}
				}, [
					E('td', { 'class': 'td steer-mono' }, target),
					E('td', { 'class': 'td steer-mono' }, c.network || ''),
					E('td', { 'class': 'td steer-mono' }, c.source_ip || ''),
					E('td', { 'class': 'td steer-mono' }, (c.chains || []).join(' → ')),
					E('td', { 'class': 'td steer-mono' }, `↓ ${formatBytes(c.download)} / ↑ ${formatBytes(c.upload)}`)
				]);
			});
			if (!rows.length) {
				rows.push(E('tr', { 'class': 'tr' }, [
					E('td', { 'class': 'td', 'colspan': '5' }, state.lastSnap?.available ? _('No matching active connections.') : _('Waiting for sing-box Clash API (127.0.0.1:9099)...'))
				]));
			}
			dom.content(tbody, rows);
			const activeSel = filtered.find((c) => c.id === state.selectedId) || filtered[0] || null;
			if (activeSel) state.selectedId = activeSel.id;
			renderInspector(activeSel);
		};

		const applySnapshot = (snap) => {
			if (!snap || typeof(snap) !== 'object') return;
			state.lastSnap = snap;
			renderConnections();
		};

		const connPane = E('div', {}, [
			E('div', { 'class': 'steer-toolbar' }, [
				searchInput,
				E('button', {
					'class': 'cbi-button cbi-button-remove',
					'click': () => requestCloseConnection('').then(() => fetchTelemetry()).then(applySnapshot)
				}, _('Close All'))
			]),
			E('div', { 'class': 'steer-conn-split' }, [
				E('div', { 'class': 'steer-conn-table-wrap steer-panel', 'style': 'padding:.4rem .6rem;' }, [
					E('table', { 'class': 'table' }, [
						E('thead', {}, [
							E('tr', { 'class': 'tr table-titles' }, [
								E('th', { 'class': 'th' }, _('Target')),
								E('th', { 'class': 'th' }, _('Proto')),
								E('th', { 'class': 'th' }, _('Source')),
								E('th', { 'class': 'th' }, _('Outbound')),
								E('th', { 'class': 'th' }, _('Traffic'))
							])
						]),
						tbody
					])
				]),
				inspector
			])
		]);

		const logPane = E('div', { 'style': 'display:none;' }, [
			E('div', { 'class': 'steer-toolbar' }, [
				logSearchInput,
				E('button', {
					'class': 'cbi-button',
					'click': () => L.resolveDefault(callLogs(), {}).then((res) => {
						state.rawLogs = String(res?.logs || (Array.isArray(res?.lines) ? res.lines.join('\n') : ''));
						renderLogs();
					})
				}, _('Refresh Logs'))
			]),
			logBox
		]);

		const btnConn = E('button', { 'class': 'steer-subtab is-active' }, _('Active Connections'));
		const btnLogs = E('button', { 'class': 'steer-subtab' }, _('Live Logs'));
		const switchSub = (tab) => {
			state.subtab = tab;
			btnConn.classList.toggle('is-active', tab === 'connections');
			btnLogs.classList.toggle('is-active', tab === 'logs');
			connPane.style.display = tab === 'connections' ? '' : 'none';
			logPane.style.display = tab === 'logs' ? '' : 'none';
			if (tab === 'logs') renderLogs();
		};
		btnConn.addEventListener('click', () => switchSub('connections'));
		btnLogs.addEventListener('click', () => switchSub('logs'));

		applySnapshot(initial);
		poll.add(() => {
			if (state.subtab === 'connections') fetchTelemetry().then(applySnapshot);
		}, 2);

		return E('div', { 'class': 'steer-page' }, [
			E('div', { 'class': 'steer-subtabs' }, [ btnConn, btnLogs ]),
			connPane,
			logPane
		]);
	}
});
