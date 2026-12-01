/* SPDX-License-Identifier: GPL-3.0-or-later */

'use strict';
'require form';
'require uci';
'require ui';
'require view';
'require rpc';
'require steer as steer';

const callSubUpdate = rpc.declare({ object: 'luci.steer', method: 'subscription_update', params: [ 'id' ], expect: { '': {} } });
const callSubNodes = rpc.declare({ object: 'luci.steer', method: 'subscription_nodes', params: [ 'id' ], expect: { '': {} } });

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
		const tunnels = uci.sections('steer', 'wireguard_tunnel') || [];
		const routes = uci.sections('steer', 'route') || [];
		const subNodes = [];
		(subNodesResp?.subscriptions || []).forEach((sub) => {
			(sub.nodes || []).forEach((n) => { if (n.id) subNodes.push(n); });
		});

		const nodeLabel = {};
		nodes.forEach((n) => { nodeLabel[n['.name']] = n.name || n['.name']; });
		subNodes.forEach((n) => { nodeLabel[n.id] = n.name || n.id; });
		const tunnelLabel = {};
		tunnels.forEach((t) => { tunnelLabel[t['.name']] = t.name || t.interface || t['.name']; });
		const routeLabel = {};
		routes.forEach((r) => { routeLabel[r['.name']] = r.name || r['.name']; });

		// 1. Routes (路由组)
		const rSec = m.section(form.GridSection, 'route', _('Routes'));
		rSec.addremove = true;
		rSec.anonymous = true;
		rSec.nodescriptions = true;

		let o = rSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;

		o = rSec.option(form.Value, 'name', _('Name'));
		o = rSec.option(form.ListValue, 'kind', _('Kind'));
		o.value('single', _('Proxy Node'));
		o.value('direct', _('Direct'));
		o.value('block', _('Reject'));
		o.value('wireguard', 'WireGuard');

		o = rSec.option(form.ListValue, 'node', _('Primary Node'));
		o.value('', '—');
		nodes.forEach((n) => o.value(n['.name'], n.name || n['.name']));
		subNodes.forEach((n) => o.value(n.id, n.name || n.id));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'node');
			return v ? (nodeLabel[v] || v) : '—';
		};
		o.depends('kind', 'single');
		o.rmempty = true;

		o = rSec.option(form.ListValue, 'udp_node', _('UDP Node'));
		o.value('', _('Same as Primary'));
		nodes.forEach((n) => o.value(n['.name'], n.name || n['.name']));
		subNodes.forEach((n) => o.value(n.id, n.name || n.id));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'udp_node');
			return v ? (nodeLabel[v] || v) : _('Same as Primary');
		};
		o.depends('kind', 'single');
		o.rmempty = true;

		o = rSec.option(form.ListValue, 'tunnel', _('WireGuard Tunnel'));
		o.value('', '—');
		tunnels.forEach((t) => o.value(t['.name'], tunnelLabel[t['.name']]));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'tunnel');
			return v ? (tunnelLabel[v] || v) : '—';
		};
		o.depends('kind', 'wireguard');
		o.rmempty = true;

		o = rSec.option(form.ListValue, 'detour', _('Detour Route'));
		o.value('', '—');
		routes.forEach((r) => o.value(r['.name'], routeLabel[r['.name']]));
		o.textvalue = function(sid) {
			const v = uci.get('steer', sid, 'detour');
			return v ? (routeLabel[v] || v) : '—';
		};
		o.depends('kind', 'single');
		o.rmempty = true;
		o.modalonly = true;

		// 2. Subscriptions (订阅源)
		const subSec = m.section(form.GridSection, 'subscription', _('Subscriptions'));
		subSec.addremove = true;
		subSec.anonymous = true;
		subSec.nodescriptions = true;

		o = subSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o = subSec.option(form.Value, 'name', _('Name'));
		o = subSec.option(form.Value, 'url', _('Subscription URL'));
		o.textvalue = function(sid) {
			const raw = uci.get('steer', sid, 'url') || '';
			try { return new URL(raw).host || raw; } catch (_) { return raw; }
		};
		o = subSec.option(form.Value, 'update_interval', _('Update Interval'));
		o.default = '24h';
		o.rmempty = true;

		o = subSec.option(form.Button, '_refresh', _('Actions'));
		o.inputtitle = _('Update Now');
		o.inputstyle = 'action';
		o.onclick = function(_ev, sectionId) {
			return L.resolveDefault(callSubUpdate(sectionId), {}).then((res) => {
				ui.addNotification(null, E('p', {}, res?.ok ? _('Subscription updated.') : (res?.error || _('Update failed.'))), res?.ok ? 'info' : 'danger');
			});
		};

		// 3. Proxy Nodes (手动代理节点)
		const nSec = m.section(form.GridSection, 'node', _('Proxy Nodes'));
		nSec.addremove = true;
		nSec.anonymous = true;
		nSec.nodescriptions = true;

		o = nSec.option(form.Flag, 'enabled', _('Enabled'));
		o.default = '1';
		o.editable = true;
		o = nSec.option(form.Value, 'name', _('Name'));
		o = nSec.option(form.ListValue, 'type', _('Protocol'));
		[ 'shadowsocks', 'vless', 'vmess', 'trojan', 'hysteria2', 'tuic', 'anytls', 'socks', 'http' ].forEach((p) => o.value(p, p));
		o = nSec.option(form.Value, 'server', _('Server'));
		o = nSec.option(form.Value, 'server_port', _('Port'));
		o.datatype = 'port';
		o = nSec.option(form.Value, 'password', _('Password / Secret'));
		o.password = true;
		o.rmempty = true;
		o.modalonly = true;
		o = nSec.option(form.Value, 'uuid', 'UUID');
		o.password = true;
		o.rmempty = true;
		o.modalonly = true;
		o = nSec.option(form.Value, 'method', _('Cipher Method'));
		o.rmempty = true;
		o.modalonly = true;
		o = nSec.option(form.Value, 'tls_server_name', _('TLS Server Name (SNI)'));
		o.rmempty = true;
		o.modalonly = true;

		// 4. WireGuard Tunnels
		const wgSec = m.section(form.GridSection, 'wireguard_tunnel', _('WireGuard Tunnels'));
		wgSec.addremove = true;
		wgSec.anonymous = true;
		wgSec.nodescriptions = true;

		o = wgSec.option(form.Value, 'interface', _('Interface'));
		o = wgSec.option(form.DynamicList, 'address', _('Local Address'));
		o = wgSec.option(form.Value, 'private_key', _('Private Key'));
		o.password = true;
		o.modalonly = true;

		return m.render();
	}
});
