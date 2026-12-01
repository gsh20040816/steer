/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require view';
'require poll';
'require dom';
'require rpc';
'require steer as steer';

const callTelemetry = rpc.declare({ object: 'luci.steer', method: 'telemetry', expect: { '': {} } });
const callCloseConnection = rpc.declare({ object: 'luci.steer', method: 'close_connection', params: [ 'id' ], expect: { '': {} } });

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

function formatRate(bps) {
	return formatBytes(Math.max(0, bps)) + '/s';
}

function renderSparkSVG(downHist, upHist) {
	const w = 640, h = 110, pad = 6;
	const maxVal = Math.max(64, ...downHist, ...upHist) * 1.15;
	const makePath = (arr) => arr.map((v, i) => {
		const x = pad + (i / Math.max(1, arr.length - 1)) * (w - pad * 2);
		const y = pad + (h - pad * 2) - (v / maxVal) * (h - pad * 2);
		return `${i === 0 ? 'M' : 'L'}${x.toFixed(1)},${y.toFixed(1)}`;
	}).join(' ');
	const dLine = makePath(downHist);
	const uLine = makePath(upHist);
	const ns = 'http://www.w3.org/2000/svg';
	const svg = document.createElementNS(ns, 'svg');
	svg.setAttribute('viewBox', `0 0 ${w} ${h}`);
	svg.setAttribute('class', 'steer-telemetry-svg');
	for (let i = 0; i <= 3; i++) {
		const y = pad + ((h - pad * 2) / 3) * i;
		const line = document.createElementNS(ns, 'line');
		line.setAttribute('x1', pad);
		line.setAttribute('x2', w - pad);
		line.setAttribute('y1', y.toFixed(1));
		line.setAttribute('y2', y.toFixed(1));
		line.setAttribute('class', 'steer-telemetry-grid');
		svg.appendChild(line);
	}
	const addSeries = (d, cls) => {
		const p = document.createElementNS(ns, 'path');
		p.setAttribute('d', d);
		p.setAttribute('class', cls);
		svg.appendChild(p);
	};
	addSeries(dLine, 'steer-telemetry-line-down');
	addSeries(uLine, 'steer-telemetry-line-up');
	return svg;
}

return view.extend({
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	load: function() {
		return fetchTelemetry();
	},

	render: function(initial) {
		steer.loadStyle(this);
		const state = {
			downHist: new Array(30).fill(0),
			upHist: new Array(30).fill(0),
			prevDown: null,
			prevUp: null,
			filter: '',
			selectedId: null,
			lastSnap: initial || {}
		};

		const metricRate = E('dd', { 'class': 'steer-mono' }, '↓ 0 B/s  ↑ 0 B/s');
		const metricTotal = E('dd', { 'class': 'steer-mono' }, '0 B / 0 B');
		const metricBypass = E('dd', { 'class': 'steer-mono' }, '0.0%');
		const metricConns = E('dd', { 'class': 'steer-mono' }, '0');
		const chartHost = E('div', { 'class': 'steer-telemetry-chart' });
		const ratioBarBypass = E('div', { 'class': 'steer-ratio-bypass', 'style': 'width:0%' });
		const ratioBarProxy = E('div', { 'class': 'steer-ratio-proxy', 'style': 'width:0%' });
		const ratioLegend = E('div', { 'class': 'steer-telemetry-sub steer-mono' }, '');
		const tbody = E('tbody');
		const inspector = E('div', { 'class': 'steer-conn-inspector' }, [
			E('div', { 'class': 'steer-telemetry-sub' }, _('Select a connection to inspect details'))
		]);

		const searchInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': _('Filter host, source IP, rule, or outbound...')
		});
		searchInput.addEventListener('input', () => {
			state.filter = searchInput.value.trim().toLowerCase();
			renderConnections();
		});

		const closeAllBtn = E('button', {
			'class': 'cbi-button cbi-button-remove',
			'click': () => requestCloseConnection('').then(() => fetchTelemetry()).then(applySnapshot)
		}, _('Close All'));

		const renderInspector = (conn) => {
			if (!conn) {
				dom.content(inspector, [ E('div', { 'class': 'steer-telemetry-sub' }, _('Select a connection to inspect details')) ]);
				return;
			}
			const target = conn.destination_port ? `${conn.host || conn.destination_ip}:${conn.destination_port}` : (conn.host || conn.destination_ip);
			dom.content(inspector, [
				E('div', { 'class': 'steer-telemetry-sub' }, _('Connection Details')),
				E('div', { 'class': 'steer-conn-inspector__title steer-mono' }, target),
				E('dl', { 'class': 'steer-conn-inspector__dl' }, [
					E('dt', {}, _('Protocol')), E('dd', { 'class': 'steer-mono' }, conn.network || '—'),
					E('dt', {}, _('Source IP')), E('dd', { 'class': 'steer-mono' }, conn.source_ip || '—'),
					E('dt', {}, _('Matched Rule')), E('dd', { 'class': 'steer-mono' }, `${conn.rule || '—'} ${conn.rule_payload || ''}`.trim()),
					E('dt', {}, _('Outbound Chain')), E('dd', { 'class': 'steer-mono' }, (conn.chains || []).join(' → ') || '—'),
					E('dt', {}, _('Traffic')), E('dd', { 'class': 'steer-mono' }, `↓ ${formatBytes(conn.download)} / ↑ ${formatBytes(conn.upload)}`)
				]),
				E('button', {
					'class': 'cbi-button cbi-button-remove',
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
				const tr = E('tr', {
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
				return tr;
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
			const down = Number(snap.download_total) || 0;
			const up = Number(snap.upload_total) || 0;
			const proxyTotal = down + up;
			const bypassBytes = Number(snap.kernel_bypass?.bytes) || 0;
			let dRate = 0, uRate = 0;
			if (state.prevDown !== null && down >= state.prevDown && up >= state.prevUp) {
				dRate = (down - state.prevDown) / 2.0;
				uRate = (up - state.prevUp) / 2.0;
			}
			state.prevDown = down;
			state.prevUp = up;
			state.downHist.shift(); state.downHist.push(dRate / 1024.0);
			state.upHist.shift(); state.upHist.push(uRate / 1024.0);

			metricRate.textContent = `↓ ${formatRate(dRate)}  ↑ ${formatRate(uRate)}`;
			metricTotal.textContent = `${formatBytes(proxyTotal)} / ${formatBytes(bypassBytes)}`;
			const grand = proxyTotal + bypassBytes;
			const bPct = grand > 0 ? (100 * bypassBytes / grand) : 0;
			const pPct = grand > 0 ? (100 - bPct) : 0;
			metricBypass.textContent = `${bPct.toFixed(1)}%`;
			metricConns.textContent = String((snap.connections || []).length);
			ratioBarBypass.style.width = `${bPct.toFixed(1)}%`;
			ratioBarProxy.style.width = `${pPct.toFixed(1)}%`;
			ratioLegend.textContent = `${_('Kernel 0x2024 Bypass')}: ${formatBytes(bypassBytes)} (${bPct.toFixed(1)}%) · ${_('Proxy Tunnel')}: ${formatBytes(proxyTotal)} (${pPct.toFixed(1)}%)`;

			dom.content(chartHost, [ renderSparkSVG(state.downHist, state.upHist) ]);
			renderConnections();
		};

		applySnapshot(initial);
		poll.add(() => fetchTelemetry().then(applySnapshot), 2);

		return E('div', { 'class': 'cbi-map steer-telemetry-page' }, [
			E('h2', {}, _('Traffic & Live Connections')),
			E('div', { 'class': 'steer-telemetry-strip' }, [
				E('dl', {}, [ E('dt', {}, _('Live Proxy Rate')), metricRate ]),
				E('dl', {}, [ E('dt', {}, _('Proxy / Kernel Bypass')), metricTotal ]),
				E('dl', {}, [ E('dt', {}, _('Kernel 0x2024 Share')), metricBypass ]),
				E('dl', {}, [ E('dt', {}, _('Active Connections')), metricConns ])
			]),
			E('div', { 'class': 'steer-telemetry-card' }, [
				E('div', { 'class': 'steer-telemetry-sub' }, _('Live Throughput (60s window)')),
				chartHost,
				E('div', { 'class': 'steer-ratio-track' }, [ ratioBarBypass, ratioBarProxy ]),
				ratioLegend
			]),
			E('div', { 'class': 'steer-telemetry-toolbar' }, [ searchInput, closeAllBtn ]),
			E('div', { 'class': 'steer-conn-split' }, [
				E('div', { 'class': 'steer-conn-table-wrap' }, [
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
	}
});
