/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require view';
'require uci';
'require poll';
'require dom';
'require rpc';
'require steer as steer';

const callTelemetry = rpc.declare({ object: 'luci.steer', method: 'telemetry', expect: { '': {} } });
const callCloseConnection = rpc.declare({ object: 'luci.steer', method: 'close_connection', params: [ 'id' ], expect: { '': {} } });
const callLogs = rpc.declare({ object: 'luci.steer', method: 'logs', expect: { '': {} } });
const callSubNodes = rpc.declare({ object: 'luci.steer', method: 'subscription_nodes', params: [ 'id' ], expect: { '': {} } });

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
			uci.load('steer'),
			fetchTelemetry(),
			L.resolveDefault(callLogs(), {}),
			L.resolveDefault(callSubNodes(''), {})
		]);
	},

	render: function([ , initial, initialLogs, subNodesResp ]) {
		steer.loadStyle();

		// Map all compiler-generated sing-box tags to human-readable names
		const routeNames = {};
		const nodeNames = {};
		const dnsNames = {};
		const tagNames = {};
		(uci.sections('steer', 'node') || []).forEach((n) => {
			const label = n.name || _('Unnamed');
			nodeNames[n['.name']] = label;
			tagNames['steer-node-' + n['.name']] = label;
		});
		(subNodesResp?.subscriptions || []).forEach((sub) => {
			(sub.nodes || []).forEach((n) => {
				if (n.id) {
					const label = n.name || _('Unnamed');
					nodeNames[n.id] = label;
					tagNames['steer-node-' + n.id] = label;
				}
			});
		});
		(uci.sections('steer', 'wireguard_tunnel') || []).forEach((w) => {
			const label = w.name || w.interface || _('Unnamed');
			tagNames['steer-wg-' + w['.name']] = label;
		});
		(uci.sections('steer', 'local_proxy') || []).forEach((lp) => {
			const label = lp.name || _('Unnamed');
			tagNames['steer-local-' + lp['.name']] = label;
		});
		(uci.sections('steer', 'rule_set') || []).forEach((rs) => {
			const label = rs.name || _('Unnamed');
			tagNames['steer-ruleset-' + rs['.name']] = label;
		});
		(uci.sections('steer', 'dns_profile') || []).forEach((d) => {
			dnsNames[d['.name']] = d.name || _('Unnamed');
		});
		(uci.sections('steer', 'route') || []).forEach((r) => {
			const id = r['.name'];
			const label = r.name || (r.kind === 'direct' ? _('Direct') : (r.kind === 'block' ? _('Reject') : _('Unnamed')));
			const udpList = Array.isArray(r.udp_nodes) ? r.udp_nodes.filter(Boolean) : (r.udp_node ? [ r.udp_node ] : []);
			routeNames[id] = label;
			tagNames['steer-route-' + id] = label;
			tagNames['steer-route-' + id + '-auto'] = _('Auto (Best)');
			tagNames['steer-route-' + id + '-udp-auto'] = _('Auto (UDP)');
			tagNames['steer-route-' + id + '-udp'] = udpList.length === 1
				? `${label} (${nodeNames[udpList[0]] || 'UDP'})`
				: `${label} (UDP)`;
		});
		const prettyTag = (t) => {
			if (tagNames[t]) return tagNames[t];
			if (t === 'steer-dns-bootstrap') return _('Bootstrap DNS');
			const dns = /^steer-dns-(.+)-via-(.+)$/.exec(t);
			if (dns) return `${dnsNames[dns[1]] || dns[1]} (${routeNames[dns[2]] || dns[2]})`;
			if (/^steer-route-.+-udp-auto$/.test(t)) return _('Auto (UDP)');
			if (/^steer-route-.+-auto$/.test(t)) return _('Auto (Best)');
			const udpMember = /^steer-route-(.+)-udp-node-(.+)$/.exec(t);
			if (udpMember) return nodeNames[udpMember[2]] || udpMember[2];
			const member = /^steer-route-(.+)-node-(.+)$/.exec(t);
			if (member) return nodeNames[member[2]] || member[2];
			const udp = /^steer-route-(.+)-udp$/.exec(t);
			if (udp) return `${routeNames[udp[1]] || udp[1]} (UDP)`;
			return t.replace(/^steer-(?:route|node|wg|local|dns|ruleset)-/, '');
		};
		const prettyChain = (chains) => (chains || []).map(prettyTag).join(' → ');
		const prettyRule = (rule, payload) => {
			let s = `${rule || ''} ${payload || ''}`.trim();
			if (!s) return '—';
			s = s.replace(/\s*=>\s*route\([^)]*\)/g, '').trim();
			if (s === 'final') return _('Default rule');
			s = s.replace(/rule_set=/g, '');
			s = s.replace(/steer-geosite-/g, 'geosite:').replace(/steer-geoip-/g, 'geoip:');
			s = s.replace(/\bsteer-(?:route|node|wg|local|dns|ruleset)-[A-Za-z0-9_.-]+/g, (m) => prettyTag(m));
			return s || '—';
		};

		const extractLogs = (res) => {
			if (res && res.ok === false) return { text: '', err: res.error || _('Unable to read logs.') };
			if (Array.isArray(res?.lines)) return { text: res.lines.join('\n'), err: '' };
			if (typeof(res?.logs) === 'string') return { text: res.logs, err: '' };
			return { text: '', err: '' };
		};

		const initLog = extractLogs(initialLogs);
		const state = {
			subtab: 'connections',
			filter: '',
			logFilter: '',
			selectedId: null,
			lastSnap: initial || {},
			rawLogs: initLog.text,
			logError: initLog.err
		};

		const tbody = E('tbody');
		const inspector = E('div', { 'class': 'steer-inspector' });
		const logBox = E('pre', { 'class': 'steer-log-box' }, '');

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
			if (state.logError) {
				logBox.textContent = `${_('Log read error')}: ${state.logError}`;
				return;
			}
			const lines = state.rawLogs ? state.rawLogs.split('\n') : [];
			const q = state.logFilter;
			const filtered = q ? lines.filter((l) => l.toLowerCase().indexOf(q) >= 0) : lines;
			logBox.textContent = filtered.length ? filtered.join('\n') : (lines.length ? _('No matching log lines.') : _('No log entries available.'));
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
					E('dt', {}, _('Matched Rule')), E('dd', { 'class': 'steer-mono' }, prettyRule(conn.rule, conn.rule_payload)),
					E('dt', {}, _('Outbound Chain')), E('dd', { 'class': 'steer-mono' }, prettyChain(conn.chains) || '—'),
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
				const hay = [ c.host, c.destination_ip, c.source_ip, c.rule, c.rule_payload, prettyRule(c.rule, c.rule_payload), prettyChain(c.chains) ].join(' ').toLowerCase();
				return hay.indexOf(q) >= 0;
			});
			const rows = filtered.map((c) => {
				const target = c.destination_port ? `${c.host || c.destination_ip}:${c.destination_port}` : (c.host || c.destination_ip);
				const out = prettyChain(c.chains);
				const traffic = `↓ ${formatBytes(c.download)}`;
				return E('tr', {
					'class': 'steer-conn-row' + (state.selectedId === c.id ? ' is-selected' : ''),
					'click': () => {
						state.selectedId = c.id;
						renderConnections();
						renderInspector(c);
					}
				}, [
					E('td', { 'class': 'col-target steer-mono', 'title': target }, target),
					E('td', { 'class': 'col-proto steer-mono' }, c.network || ''),
					E('td', { 'class': 'col-src steer-mono', 'title': c.source_ip || '' }, c.source_ip || ''),
					E('td', { 'class': 'col-out steer-mono', 'title': out }, out),
					E('td', { 'class': 'col-bytes steer-mono' }, traffic)
				]);
			});
			if (!rows.length) {
				rows.push(E('tr', {}, [
					E('td', { 'colspan': '5', 'style': 'text-align:center;padding:1.5rem;' }, state.lastSnap?.available ? _('No matching active connections.') : _('Waiting for live telemetry...'))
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
					'class': 'cbi-button cbi-button-action',
					'click': (ev) => {
						const btn = ev.currentTarget;
						btn.disabled = true;
						fetchTelemetry().then(applySnapshot).finally(() => { btn.disabled = false; });
					}
				}, _('Refresh')),
				E('button', {
					'class': 'cbi-button cbi-button-remove',
					'click': () => requestCloseConnection('').then(() => fetchTelemetry()).then(applySnapshot)
				}, _('Close All'))
			]),
			E('div', { 'class': 'steer-conn-split' }, [
				E('div', { 'class': 'steer-conn-table-wrap steer-panel', 'style': 'padding:.35rem .5rem;' }, [
					E('table', { 'class': 'steer-conn-table' }, [
						E('thead', {}, [
							E('tr', {}, [
								E('th', { 'class': 'col-target' }, _('Target')),
								E('th', { 'class': 'col-proto' }, _('Proto')),
								E('th', { 'class': 'col-src' }, _('Source')),
								E('th', { 'class': 'col-out' }, _('Outbound')),
								E('th', { 'class': 'col-bytes' }, _('Traffic'))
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
					'class': 'cbi-button cbi-button-action',
					'click': () => L.resolveDefault(callLogs(), {}).then((res) => {
						const parsed = extractLogs(res);
						state.rawLogs = parsed.text;
						state.logError = parsed.err;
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
		renderLogs();
		poll.add(() => {
			if (state.subtab === 'connections') fetchTelemetry().then(applySnapshot);
		}, 2);

		return E('div', { 'class': 'steer-page' }, [
			E('div', { 'class': 'steer-header' }, [
				E('div', { 'class': 'steer-header__title' }, [
					E('span', { 'class': 'steer-header__name' }, _('Connections & Logs'))
				]),
				E('div', { 'class': 'steer-subtabs' }, [ btnConn, btnLogs ])
			]),
			connPane,
			logPane
		]);
	}
});
