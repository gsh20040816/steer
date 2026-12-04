/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require view';
'require uci';
'require ui';
'require poll';
'require dom';
'require rpc';
'require steer as steer';

const callTelemetry = rpc.declare({ object: 'luci.steer', method: 'telemetry', expect: { '': {} } });
const callSetEnabled = rpc.declare({ object: 'luci.steer', method: 'set_enabled', params: [ 'enabled' ], expect: { '': {} } });
const callApplySaved = rpc.declare({ object: 'luci.steer', method: 'apply_saved', expect: { '': {} } });
const callProbe = rpc.declare({ object: 'luci.steer', method: 'overview_probe', params: [ 'kind' ], expect: { '': {} } });
const callSubNodes = rpc.declare({ object: 'luci.steer', method: 'subscription_nodes', params: [ 'id' ], expect: { '': {} } });
const callSelectProxy = rpc.declare({ object: 'luci.steer', method: 'select_proxy', params: [ 'group', 'target' ], expect: { '': {} } });
const callDelayTest = rpc.declare({ object: 'luci.steer', method: 'delay_test', params: [ 'group', 'target' ], expect: { '': {} } });

function asList(value) {
	if (value == null) return [];
	return (Array.isArray(value) ? value : [ value ])
		.map((item) => String(item || '').trim())
		.filter(Boolean);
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
	const w = 640, h = 118, pad = 6;
	const maxKB = Math.max(64, ...downHist, ...upHist) * 1.15;
	const makePath = (arr) => arr.map((v, i) => {
		const x = pad + (i / Math.max(1, arr.length - 1)) * (w - pad * 2);
		const y = pad + (h - pad * 2) - (v / maxKB) * (h - pad * 2);
		return `${i === 0 ? 'M' : 'L'}${x.toFixed(1)},${y.toFixed(1)}`;
	}).join(' ');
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
	const addPath = (d, cls) => {
		const p = document.createElementNS(ns, 'path');
		p.setAttribute('d', d);
		p.setAttribute('class', cls);
		svg.appendChild(p);
	};
	addPath(makePath(downHist), 'steer-telemetry-line-down');
	addPath(makePath(upHist), 'steer-telemetry-line-up');
	return { svg, maxLabel: formatRate(maxKB * 1024) };
}

return view.extend({
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	load: function() {
		return Promise.all([
			uci.load('steer'),
			steer.overviewState(),
			L.resolveDefault(callTelemetry(), {}),
			L.resolveDefault(callSubNodes(''), {})
		]);
	},

	render: function([ , overviewState, initialTelemetry, subNodesResp ]) {
		steer.loadStyle();

		const state = {
			downHist: new Array(30).fill(0),
			upHist: new Array(30).fill(0),
			prevDown: null,
			prevUp: null,
			memberDelays: {},
			lastProxies: null
		};

		// Map raw UCI + subscription node/tunnel IDs to human-readable display names
		const nameById = {};
		(uci.sections('steer', 'node') || []).forEach((n) => {
			nameById[n['.name']] = n.name || _('Unnamed');
		});
		(subNodesResp?.subscriptions || []).forEach((sub) => {
			(sub.nodes || []).forEach((n) => {
				if (n.id) nameById[n.id] = n.name || _('Unnamed');
			});
		});
		(uci.sections('steer', 'wireguard_tunnel') || []).forEach((w) => {
			nameById[w['.name']] = w.name || w.interface || _('Unnamed');
		});
		const labelFor = (id) => nameById[id] || _('Missing node');
		const delayForTag = (tag, proxiesMap) => {
			const live = Number(state.memberDelays[tag]) || 0;
			if (live > 0) return live;
			const hist = Number(proxiesMap?.[tag]?.delay_ms) || 0;
			return hist > 0 ? hist : 0;
		};
		const prettyMemberTag = (tag, proxiesMap, includeDelay) => {
			let base = nameById[tag] || tag;
			if (/^steer-route-.+-udp-auto$/.test(tag)) base = _('Auto (UDP)');
			else if (/^steer-route-.+-auto$/.test(tag)) base = _('Auto (Best)');
			else {
				const udpMember = /^steer-route-(.+)-udp-node-(.+)$/.exec(tag);
				if (udpMember) base = labelFor(udpMember[2]);
				else {
					const member = /^steer-route-(.+)-node-(.+)$/.exec(tag);
					if (member) base = labelFor(member[2]);
				}
			}
			if (includeDelay) {
				const ms = delayForTag(tag, proxiesMap);
				if (ms > 0) return `${base} · ${ms} ms`;
			}
			return base;
		};
		const routeKindLabel = (kind) => {
			switch (kind) {
			case 'direct': return _('Direct');
			case 'block': return _('Reject');
			case 'single': return steer.uiSpecLabel('Single node');
			case 'wireguard': return steer.uiSpecLabel('WireGuard');
			default: return _('Route');
			}
		};

		const active = overviewState?.active || {};
		const enabled = uci.get('steer', 'main', 'enabled') === '1';
		const healthy = active?.healthy === true;

		const statusDot = E('span', { 'class': 'steer-dot ' + (enabled ? (healthy ? 'is-ok' : 'is-warn') : '') });
		const statusTitle = E('span', { 'class': 'steer-header__name' },
			enabled ? (healthy ? _('Steer Running') : _('Steer Degraded')) : _('Steer Paused'));

		const toggleBtn = E('button', {
			'class': 'cbi-button ' + (enabled ? 'cbi-button-reset' : 'cbi-button-action'),
			'click': () => {
				toggleBtn.disabled = true;
				L.resolveDefault(callSetEnabled(!enabled), {}).then(() => window.location.reload());
			}
		}, enabled ? _('Pause') : _('Enable'));

		const applyBtn = E('button', {
			'class': 'cbi-button cbi-button-apply',
			'click': () => {
				applyBtn.disabled = true;
				L.resolveDefault(callApplySaved(), {}).then(() => {
					applyBtn.disabled = false;
					ui.addNotification(null, E('p', {}, _('Configuration applied.')), 'info');
				});
			}
		}, _('Apply Now'));
		const diffBtn = E('button', {
			'class': 'cbi-button cbi-button-action',
			'click': () => {
				if (typeof(steer.showDiffModal) == 'function') {
					steer.showDiffModal(() => applyBtn.click(), true);
				}
			}
		}, _('View Changes'));
		if (typeof(steer.diffSummaryText) == 'function') {
			L.resolveDefault(rpc.declare({ object: 'luci.steer', method: 'diff', expect: { '': {} } })(), null).then((diff) => {
				if (diff?.ok === true) applyBtn.title = steer.diffSummaryText(diff);
			});
		}

		const metricRate = E('div', { 'class': 'steer-metric__value' }, '↓ 0 B/s  ↑ 0 B/s');
		const metricTraffic = E('div', { 'class': 'steer-metric__value' }, '0 B / 0 B');
		const metricBypass = E('div', { 'class': 'steer-metric__value is-ok' }, '0.0%');
		const metricConns = E('div', { 'class': 'steer-metric__value' }, '0');

		const chartHost = E('div');
		const chartYMax = E('span', { 'class': 'steer-chart-ymax steer-mono' }, '');
		const ratioBypass = E('div', { 'class': 'steer-ratio-bypass', 'style': 'width:0%' });
		const ratioProxy = E('div', { 'class': 'steer-ratio-proxy', 'style': 'width:0%' });
		const ratioText = E('div', { 'class': 'steer-subtle steer-mono' }, '');
		const probeOutput = E('div', { 'class': 'steer-muted steer-mono' }, _('Click a probe button to test direct or proxy reachability.'));

		const runProbe = (kind) => {
			probeOutput.textContent = _('Running probe...');
			L.resolveDefault(callProbe(kind), {}).then((res) => {
				if (res?.ok) {
					const ms = res.latency_ms != null ? `${res.latency_ms} ms` : '';
					probeOutput.textContent = `${kind.toUpperCase()}: OK ${ms} ${res.summary || ''}`.trim();
				} else {
					probeOutput.textContent = `${kind.toUpperCase()}: ${res?.error_summary || res?.error || _('Failed')}`;
				}
			});
		};

		const routes = uci.sections('steer', 'route') || [];
		const routeControllers = [];
		const routeRows = routes.map((r) => {
			const id = r['.name'];
			const kind = r.kind || 'single';
			const name = r.name || (kind === 'direct' ? _('Direct') : (kind === 'block' ? _('Reject') : _('Unnamed')));
			const primaryList = asList(r.nodes).length ? asList(r.nodes) : (r.node ? [ r.node ] : []);
			const udpList = asList(r.udp_nodes).length ? asList(r.udp_nodes) : (r.udp_node ? [ r.udp_node ] : []);

			let target = '—';
			if (kind === 'direct') target = _('Direct');
			else if (kind === 'block') target = _('Reject');
			else if (primaryList.length > 1) target = '%s +%d'.format(labelFor(primaryList[0]), primaryList.length - 1);
			else if (primaryList.length === 1) target = labelFor(primaryList[0]);
			else if (r.tunnel) target = labelFor(r.tunnel);

			const staticUdp = udpList.length > 1
				? 'UDP: %s +%d'.format(labelFor(udpList[0]), udpList.length - 1)
				: (udpList.length === 1 ? 'UDP: %s'.format(labelFor(udpList[0])) : '');

			const subtitleEl = E('div', { 'class': 'steer-subtle steer-mono' },
				`${routeKindLabel(kind)}${staticUdp ? ' · ' + staticUdp : ''}`);
			const staticPill = E('span', { 'class': 'steer-pill ' + (kind === 'direct' ? 'is-ok' : 'is-accent') }, target);
			const disabledPill = r.enabled === '0' ? E('span', { 'class': 'steer-pill is-warn' }, _('Disabled')) : null;
			const actionsHost = E('div', { 'class': 'steer-btn-group' },
				disabledPill ? [ staticPill, disabledPill ] : [ staticPill ]);

			const makeSelector = (groupTag, ariaLabel, isUdp) => {
				let selectEl = null;
				let wrapperEl = null;
				let prevAllKey = '';
				let currentNow = '';
				let switching = false;

				return (proxiesMap) => {
					const proxy = proxiesMap?.[groupTag];
					const all = Array.isArray(proxy?.all) ? proxy.all : [];
					if (all.length <= 1) {
						selectEl = null;
						wrapperEl = null;
						prevAllKey = '';
						currentNow = '';
						return null;
					}
					const allKey = all.join('\0');
					const now = proxy?.now || '';
					const autoProxy = proxiesMap?.[groupTag + '-auto'];
					const autoHint = (now === groupTag + '-auto' && autoProxy?.now)
						? prettyMemberTag(autoProxy.now, proxiesMap, true)
						: '';

					if (!selectEl || allKey !== prevAllKey) {
						const optionEls = all.map((memberTag) => E('option', {
							'value': memberTag,
							'selected': memberTag === now ? '' : null
						}, prettyMemberTag(memberTag, proxiesMap, true)));
						selectEl = E('select', {
							'class': 'cbi-input-select steer-route-select',
							'aria-label': ariaLabel,
							'title': autoHint,
							'change': (ev) => {
								const nextVal = String(ev?.target?.value || ev?.currentTarget?.value || selectEl.value || '');
								if (!nextVal || nextVal === currentNow) return;
								const previousVal = currentNow;
								switching = true;
								selectEl.disabled = true;
								L.resolveDefault(callSelectProxy(groupTag, nextVal), { ok: false }).then((res) => {
									switching = false;
									selectEl.disabled = false;
									if (res?.ok === true) {
										currentNow = nextVal;
										return L.resolveDefault(callTelemetry(), {}).then(applyTelemetry);
									}
									selectEl.value = previousVal;
									ui.addNotification(null, E('p', {}, res?.error || _('Failed to switch proxy.')), 'danger');
								});
							}
						}, optionEls);
						selectEl.value = now;
						prevAllKey = allKey;
						currentNow = now;
						wrapperEl = isUdp
							? E('span', { 'class': 'steer-route-udp-group' }, [
								E('span', { 'class': 'steer-subtle steer-mono' }, 'UDP:'),
								selectEl
							])
							: selectEl;
					}
					else {
						selectEl.title = autoHint;
						if (Array.isArray(selectEl.children)) {
							all.forEach((memberTag, idx) => {
								const opt = selectEl.children[idx];
								const nextLabel = prettyMemberTag(memberTag, proxiesMap, true);
								if (opt && opt.textContent !== nextLabel)
									opt.textContent = nextLabel;
							});
						}
						if (!switching && document.activeElement !== selectEl && now && selectEl.value !== now) {
							selectEl.value = now;
							currentNow = now;
						}
					}
					return wrapperEl;
				};
			};

			const updatePrimary = makeSelector('steer-route-' + id, name, false);
			const updateUDP = makeSelector('steer-route-' + id + '-udp', `${name} (UDP)`, true);

			routeControllers.push((proxiesMap) => {
				const primaryCtrl = updatePrimary(proxiesMap);
				const udpCtrl = updateUDP(proxiesMap);
				const nextSubtitle = (!udpCtrl && staticUdp)
					? `${routeKindLabel(kind)} · ${staticUdp}`
					: routeKindLabel(kind);
				if (subtitleEl.textContent !== nextSubtitle)
					subtitleEl.textContent = nextSubtitle;

				const nextChildren = [ primaryCtrl || staticPill ];
				if (udpCtrl) nextChildren.push(udpCtrl);
				if (disabledPill) nextChildren.push(disabledPill);

				const prev = actionsHost.children || [];
				const same = prev.length === nextChildren.length && nextChildren.every((el, idx) => prev[idx] === el);
				if (!same)
					dom.content(actionsHost, nextChildren);
			});

			return E('div', { 'class': 'steer-route-row' }, [
				E('div', {}, [
					E('div', { 'style': 'font-weight:500;' }, name),
					subtitleEl
				]),
				actionsHost
			]);
		});

		const bypassGeo = uci.get('steer', 'main', 'bypass_geoip_cn') === '1';
		const bypassIfaces = uci.get('steer', 'main', 'bypass_iface') || [];
		const bypassSuffix = uci.get('steer', 'main', 'bypass_ipv6_suffix') || [];
		const ifaceList = Array.isArray(bypassIfaces) ? bypassIfaces : (bypassIfaces ? [ bypassIfaces ] : []);
		const suffixList = Array.isArray(bypassSuffix) ? bypassSuffix : (bypassSuffix ? [ bypassSuffix ] : []);

		const applyTelemetry = (snap) => {
			if (!snap || typeof(snap) !== 'object') return;
			state.lastProxies = snap.proxies || null;
			routeControllers.forEach((update) => update(snap.proxies));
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
			metricTraffic.textContent = `${formatBytes(proxyTotal)} / ${formatBytes(bypassBytes)}`;
			const grand = proxyTotal + bypassBytes;
			const bPct = grand > 0 ? (100 * bypassBytes / grand) : 0;
			const pPct = grand > 0 ? (100 - bPct) : 0;
			metricBypass.textContent = `${bPct.toFixed(1)}%`;
			metricConns.textContent = String((snap.connections || []).length);
			ratioBypass.style.width = `${bPct.toFixed(1)}%`;
			ratioProxy.style.width = `${pPct.toFixed(1)}%`;
			ratioText.textContent = `${_('Kernel 0x2024 Bypass')}: ${formatBytes(bypassBytes)} · ${_('Proxy Tunnel')}: ${formatBytes(proxyTotal)}`;
			const chart = renderSparkSVG(state.downHist, state.upHist);
			chartYMax.textContent = chart.maxLabel;
			dom.content(chartHost, [ chart.svg ]);
		};

		applyTelemetry(initialTelemetry);
		poll.add(() => L.resolveDefault(callTelemetry(), {}).then(applyTelemetry), 2);

		const delayBtn = E('button', {
			'class': 'cbi-button cbi-button-action',
			'click': () => {
				const proxiesMap = state.lastProxies || {};
				const requests = [];
				routes.forEach((r) => {
					if (r.enabled === '0' || (r.kind && r.kind !== 'single')) return;
					const baseTag = 'steer-route-' + r['.name'];
					[ baseTag, baseTag + '-udp' ].forEach((tag) => {
						const info = proxiesMap[tag];
						if (!info) return;
						if (Array.isArray(info.all) && info.all.length > 1) {
							requests.push(L.resolveDefault(callDelayTest(tag, ''), {}));
						} else {
							requests.push(L.resolveDefault(callDelayTest('', tag), {}));
						}
					});
				});
				if (!requests.length) return;
				delayBtn.disabled = true;
				delayBtn.textContent = _('Testing…');
				return Promise.all(requests).then((results) => {
					results.forEach((res) => {
						if (res?.ok === true && res.delays && typeof(res.delays) == 'object') {
							Object.entries(res.delays).forEach(([ k, v ]) => {
								if (Number(v) > 0) state.memberDelays[k] = Number(v);
							});
						}
					});
					delayBtn.disabled = false;
					delayBtn.textContent = _('Test Delays');
					return L.resolveDefault(callTelemetry(), {}).then(applyTelemetry);
				});
			}
		}, _('Test Delays'));

		return E('div', { 'class': 'steer-page' }, [
			E('div', { 'class': 'steer-header' }, [
				E('div', { 'class': 'steer-header__title' }, [ statusDot, statusTitle ]),
				E('div', { 'class': 'steer-header__actions steer-btn-group' }, [ toggleBtn, diffBtn, applyBtn ])
			]),

			E('div', { 'class': 'steer-metrics' }, [
				E('div', { 'class': 'steer-metric' }, [ E('div', { 'class': 'steer-metric__label' }, _('Live Proxy Rate')), metricRate ]),
				E('div', { 'class': 'steer-metric' }, [ E('div', { 'class': 'steer-metric__label' }, _('Proxy / Kernel Bypass')), metricTraffic ]),
				E('div', { 'class': 'steer-metric' }, [ E('div', { 'class': 'steer-metric__label' }, _('Kernel 0x2024 Share')), metricBypass ]),
				E('div', { 'class': 'steer-metric' }, [ E('div', { 'class': 'steer-metric__label' }, _('Active Connections')), metricConns ])
			]),

			E('div', { 'class': 'steer-grid-2' }, [
				E('div', { 'class': 'steer-panel' }, [
					E('div', { 'class': 'steer-panel__head' }, [
						E('span', { 'class': 'steer-panel__title' }, _('Live Throughput (60s window)')),
						E('span', { 'class': 'steer-subtle' }, _('Blue: Down · Green: Up'))
					]),
					E('div', { 'class': 'steer-chart-wrap' }, [ chartYMax, chartHost ]),
					E('div', { 'class': 'steer-ratio-track' }, [ ratioBypass, ratioProxy ]),
					ratioText
				]),
				E('div', { 'class': 'steer-panel' }, [
					E('div', { 'class': 'steer-panel__head' }, [
						E('span', { 'class': 'steer-panel__title' }, _('Active Routes')),
						E('div', { 'class': 'steer-btn-group' }, [
							delayBtn,
							E('span', { 'class': 'steer-pill ' + (bypassGeo ? 'is-ok' : '') },
								bypassGeo ? _('GeoIP CN Bypass On') : _('GeoIP CN Bypass Off'))
						])
					]),
					E('div', { 'class': 'steer-route-list' }, routeRows.length ? routeRows : [ E('div', { 'class': 'steer-muted' }, _('No routes configured.')) ]),
					(ifaceList.length || suffixList.length)
						? E('div', { 'class': 'steer-subtle steer-mono', 'style': 'margin-top:.75rem;padding-top:.6rem;border-top:1px solid var(--steer-line);' },
							[
								ifaceList.length ? `${_('Bypass Interfaces')}: ${ifaceList.join(', ')}` : '',
								suffixList.length ? `${_('IPv6 Suffixes')}: ${suffixList.join(', ')}` : ''
							].filter(Boolean).join(' · '))
						: ''
				])
			]),

			E('div', { 'class': 'steer-panel' }, [
				E('div', { 'class': 'steer-panel__head' }, [
					E('span', { 'class': 'steer-panel__title' }, _('Connectivity Probe')),
					E('div', { 'class': 'steer-btn-group' }, [
						E('button', { 'class': 'cbi-button cbi-button-action', 'click': () => runProbe('direct') }, _('Direct Probe')),
						E('button', { 'class': 'cbi-button cbi-button-action', 'click': () => runProbe('proxy') }, _('Proxy Probe')),
						E('button', { 'class': 'cbi-button cbi-button-action', 'click': () => runProbe('speedtest') }, _('Speedtest Probe'))
					])
				]),
				probeOutput
			])
		]);
	}
});
