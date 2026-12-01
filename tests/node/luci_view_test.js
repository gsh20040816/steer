'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const ROOT = path.resolve(__dirname, '../..');
const VIEW_DIR = path.join(ROOT, 'luci-app-steer/htdocs/luci-static/resources/view/steer');
const EXPECTED_VIEWS = ['overview.js', 'nodes.js', 'rules.js', 'connections.js', 'settings.js'];

for (const file of EXPECTED_VIEWS) {
	const full = path.join(VIEW_DIR, file);
	assert.ok(fs.existsSync(full), `missing LuCI view ${file}`);
	const src = fs.readFileSync(full, 'utf8');
	// Verify valid JavaScript syntax (wrapped in function to allow top-level return)
	new vm.Script(`(function(){\n${src}\n})`, { filename: file });
	assert.ok(src.includes("'require steer as steer'"), `${file} must import steer via 'require steer as steer'`);
	assert.ok(!src.includes('ensureStylesheet'), `${file} must use steer.loadStyle instead of ensureStylesheet`);
}

const menu = JSON.parse(fs.readFileSync(
	path.join(ROOT, 'luci-app-steer/root/usr/share/luci/menu.d/luci-app-steer.json'), 'utf8'
));
const keys = Object.keys(menu)
	.filter((k) => k.startsWith('admin/services/steer/'))
	.sort((a, b) => menu[a].order - menu[b].order)
	.map((k) => k.split('/').pop());
assert.deepEqual(keys, ['overview', 'nodes', 'rules', 'connections', 'settings']);

if (typeof String.prototype.format != 'function') {
	Object.defineProperty(String.prototype, 'format', {
		value: function(...values) {
			let index = 0;
			return String(this).replace(/%[sd]/g, () => String(values[index++]));
		}
	});
}

const uiSpec = JSON.parse(fs.readFileSync(path.join(ROOT, 'ui/steer-ui-spec.json'), 'utf8'));

function element(tag, attributes, children) {
	if (Array.isArray(tag)) {
		children = attributes;
		attributes = {};
	}
	else if (arguments.length == 2 &&
		(Array.isArray(attributes) || typeof attributes != 'object' || attributes == null)) {
		children = attributes;
		attributes = {};
	}
	const vals = children == null ? [] : (Array.isArray(children) ? children : [ children ]);
	const node = {
		tag,
		attributes: attributes || {},
		children: vals,
		style: {},
		disabled: !!attributes?.disabled,
		hidden: attributes?.hidden != null,
		title: attributes?.title || '',
		value: attributes?.value || '',
		listeners: {},
		get textContent() {
			if (this._textContent !== undefined) return this._textContent;
			return this.children.map((c) => typeof c == 'string' ? c : (c?.textContent || '')).join(' ');
		},
		set textContent(v) { this._textContent = String(v); },
		addEventListener(name, listener) { (this.listeners[name] ||= []).push(listener); },
		append(child) { this.children.push(child); },
		prepend(child) { this.children.unshift(child); },
		appendChild(child) { this.children.push(child); return child; },
		replaceChildren(...rep) { this.children = rep; },
		setAttribute(name, val) { this.attributes[name] = String(val); },
		getAttribute(name) { return this.attributes[name]; },
		hasAttribute(name) { return Object.hasOwn(this.attributes, name); },
		matches(sel) { return sel == this.tag; },
		closest() { return null; },
		remove() { this.removed = true; },
		querySelector(selector) {
			if (selector.startsWith('.')) {
				const cls = selector.slice(1);
				return findElements(this, (c) => String(c.attributes?.class || '').split(/\s+/).includes(cls))[0] || null;
			}
			const tagMatch = selector.match(/^([a-z0-9]+)/i);
			if (tagMatch)
				return findElements(this, (c) => c !== this && c.tag == tagMatch[1])[0] || null;
			return null;
		},
		querySelectorAll(selector) {
			if (selector.startsWith('.')) {
				const cls = selector.slice(1);
				return findElements(this, (c) => String(c.attributes?.class || '').split(/\s+/).includes(cls));
			}
			return findElements(this, (c) => c !== this && c.tag == selector);
		}
	};
	node.classList = {
		contains: (name) => String(node.attributes.class || '').split(/\s+/).includes(name),
		add: (...names) => {
			const s = new Set(String(node.attributes.class || '').split(/\s+/).filter(Boolean));
			names.forEach((n) => s.add(n));
			node.attributes.class = [ ...s ].join(' ');
		},
		remove: (...names) => {
			const rem = new Set(names);
			node.attributes.class = String(node.attributes.class || '').split(/\s+/)
				.filter((n) => n && !rem.has(n)).join(' ');
		},
		toggle: (name, force) => {
			const on = force == null ? !node.classList.contains(name) : !!force;
			if (on) node.classList.add(name); else node.classList.remove(name);
			return on;
		}
	};
	return node;
}

function findElements(root, predicate) {
	if (root == null || typeof root != 'object') return [];
	const out = predicate(root) ? [ root ] : [];
	for (const c of root.children || [])
		out.push(...findElements(c, predicate));
	return out;
}

function createHarness(initialSections, rpcHandlers = {}) {
	const sections = JSON.parse(JSON.stringify(initialSections));
	const notifications = [];
	const applyCalls = [];
	const maps = [];

	const uci = {
		load: () => Promise.resolve(),
		changes: () => Promise.resolve({}),
		sections: (_cfg, type) => (sections[type] || []).map((s) => ({ ...s })),
		add: (_cfg, type, sid) => {
			const s = { '.name': sid, '.type': type };
			(sections[type] ||= []).push(s);
			return sid;
		},
		remove: (_cfg, sid) => {
			for (const list of Object.values(sections)) {
				const idx = list.findIndex((s) => s['.name'] == sid);
				if (idx >= 0) list.splice(idx, 1);
			}
		},
		save: () => Promise.resolve(),
		get: (_cfg, sid, opt) => {
			const s = Object.values(sections).flat().find((c) => c['.name'] == sid);
			return opt == null ? s : s?.[opt];
		},
		set: (_cfg, sid, opt, val) => {
			const s = Object.values(sections).flat().find((c) => c['.name'] == sid);
			if (s) s[opt] = val;
		},
		unset: (_cfg, sid, opt) => {
			const s = Object.values(sections).flat().find((c) => c['.name'] == sid);
			if (s) delete s[opt];
		},
		move: (_cfg, sid, targetId, after) => {
			for (const list of Object.values(sections)) {
				const from = list.findIndex((s) => s['.name'] == sid);
				const to = list.findIndex((s) => s['.name'] == targetId);
				if (from < 0 || to < 0) continue;
				const [ item ] = list.splice(from, 1);
				const nextTo = list.findIndex((s) => s['.name'] == targetId);
				list.splice(nextTo + (after ? 1 : 0), 0, item);
				return true;
			}
			return false;
		}
	};

	class Option {
		constructor(widget, key, label, description) {
			this.widget = widget;
			this.option = key;
			this.title = label;
			this.description = description;
			this.values = [];
			this.dependencies = [];
		}
		cbid(sid) { return `cbid.steer.${sid}.${this.option}`; }
		value(val, label) { this.values.push([ String(val), String(label == null ? val : label) ]); }
		depends(...args) { this.dependencies.push(args); }
		cfgvalue(sid) { return uci.get('steer', sid, this.option); }
		write(sid, val) { uci.set('steer', sid, this.option, val); }
		remove(sid) { uci.unset('steer', sid, this.option); }
	}
	class Flag {
		renderWidget(sid, _idx, cfgvalue) {
			return element('div', { 'class': 'cbi-checkbox' }, [
				element('input', { type: 'checkbox', checked: cfgvalue == '1' ? 'checked' : undefined })
			]);
		}
	}
	class Value { renderWidget() { return element('input', { type: 'text' }); } }
	class DummyValue { renderWidget() { return element('div'); } }
	class ListValue {
		formvalue(sid) { return uci.get('steer', sid, this.option); }
		renderWidget() { return element('select'); }
	}
	class MultiValue { renderWidget() { return element('div'); } }
	class DynamicList { renderWidget() { return element('div'); } }
	class Button { renderWidget() { return element('button'); } }
	class TextValue {
		renderWidget() { return element('textarea'); }
	}
	TextValue.extend = function(def) {
		class Ext extends TextValue {}
		Object.assign(Ext.prototype, def);
		return Ext;
	};

	class Section {
		constructor(type, sectionType, title) {
			this.type = type;
			this.sectiontype = sectionType;
			this.sectionType = sectionType;
			this.title = title;
			this.options = [];
			this.tabs = [];
		}
		tab(name, title) { this.tabs.push({ name, title }); }
		option(widget, key, label, description) {
			const opt = new Option(widget, key, label, description);
			this.options.push(opt);
			return opt;
		}
		taboption(_tab, widget, key, label, description) {
			return this.option(widget, key, label, description);
		}
		cfgsections() { return uci.sections('steer', this.sectiontype).map((s) => s['.name']); }
		renderSectionAdd() {
			const input = element('input', { 'class': 'cbi-section-create-name' });
			const button = element('button', { 'class': 'cbi-button-add' }, 'Add');
			return element('div', { 'class': 'cbi-section-create' }, [ input, button ]);
		}
		renderRowActions() {
			return element('td', { 'class': 'cbi-section-actions' }, element('div', {}, [
				element('button', { 'class': 'cbi-button cbi-button-edit' }, 'Edit'),
				element('button', { 'class': 'cbi-button cbi-button-remove' }, 'Delete')
			]));
		}
		handleAdd(_ev, sid) {
			return this.map.data.add(this.map.config, this.sectiontype, sid);
		}
		handleRemove(sid) {
			uci.remove('steer', sid);
		}
	}

	class Map {
		constructor(config, title) {
			this.config = config;
			this.title = title;
			this.data = uci;
			this.sections = [];
			maps.push(this);
		}
		section(type, ...args) {
			const sectionType = type == 'NamedSection' ? args[1] : args[0];
			const title = type == 'NamedSection' ? args[2] : args[1];
			const sec = new Section(type, sectionType, title);
			if (type == 'NamedSection') sec.sectionId = args[0];
			sec.map = this;
			this.sections.push(sec);
			return sec;
		}
		render() { return Promise.resolve(element('form')); }
	}

	const form = {
		Map, GridSection: 'GridSection', TableSection: 'TableSection', NamedSection: 'NamedSection',
		Flag, Value, DummyValue, ListValue, MultiValue, DynamicList, TextValue, Button
	};
	const rpc = {
		declare: ({ method }) => (...args) => {
			if (rpcHandlers[method]) return Promise.resolve(rpcHandlers[method](...args));
			return Promise.resolve({});
		}
	};
	const ui = {
		addNotification: (title, content, level) => notifications.push({ title, content, level }),
		showModal: () => {},
		hideModal: () => {},
		changes: { renderChangeIndicator: () => {} }
	};
	const dom = {
		content: (target, children) => {
			target.children = Array.isArray(children) ? children : [ children ];
		}
	};
	const poll = { add: () => {} };
	const L = {
		resolveDefault: (p, fb) => Promise.resolve(p).catch(() => fb),
		resource: (r) => r,
		url: (u) => '/' + u
	};
	const document = {
		head: { appendChild: () => {} },
		body: { append: () => {} },
		getElementById: () => null,
		createElementNS: (_ns, tag) => element(tag)
	};
	const window = {
		location: { search: '', pathname: '/cgi-bin/luci/admin/services/steer/nodes', href: '' },
		addEventListener: () => {},
		removeEventListener: () => {},
		dispatchEvent: () => {},
		requestAnimationFrame: (cb) => cb(),
		setTimeout: (cb) => cb()
	};
	const _ = (s) => String(s);

	const steerSrc = fs.readFileSync(path.join(ROOT, 'luci-app-steer/htdocs/luci-static/resources/steer.js'), 'utf8');
	const steer = new Function('baseclass', 'rpc', 'uci', 'ui', 'uiSpec', 'E', '_', 'L', 'document', 'window', steerSrc)(
		{ extend: (v) => v }, rpc, uci, ui, uiSpec, element, _, L, document, window
	);
	const origApply = steer.apply;
	steer.apply = function(view, ev, mode) {
		applyCalls.push({ view, ev, mode });
		return Promise.resolve({ ok: true });
	};

	function loadView(name) {
		const src = fs.readFileSync(path.join(VIEW_DIR, name), 'utf8');
		return new Function('view', 'form', 'uci', 'ui', 'rpc', 'poll', 'dom', 'steer', 'uiSpec', 'E', '_', 'L', 'document', 'window', src)(
			{ extend: (v) => v }, form, uci, ui, rpc, poll, dom, steer, uiSpec, element, _, L, document, window
		);
	}

	return { sections, uci, notifications, applyCalls, maps, steer, loadView, origApply };
}

async function runTests() {
	// 1. CSS checks
	const css = fs.readFileSync(path.join(ROOT, 'luci-app-steer/htdocs/luci-static/resources/steer/steer.css'), 'utf8');
	assert.ok(!css.includes('divide-y'), 'steer.css must not contain invalid divide-y property');
	assert.ok(!/\.steer-inspector__dl\s+dd\s*\{[^}]*white-space\s*:\s*nowrap/.test(css),
		'steer.css .steer-inspector__dl dd must not force white-space: nowrap');

	// 2. nodes.js checks
	{
		const h = createHarness({
			route: [
				{ '.name': 'direct', kind: 'direct' },
				{ '.name': 'block', enabled: '0', kind: 'block' },
				{ '.name': 'route_1', enabled: '1', name: 'HK Route', kind: 'single', node: 'node_1' }
			],
			node: [
				{ '.name': 'node_1', enabled: '1', name: 'HK VLESS', type: 'vless', server: 'hk.example', server_port: '443', uuid: '00000000-0000-4000-8000-000000000001' }
			],
			subscription: [
				{ '.name': 'sub_a', enabled: '1', name: 'Feed A', url: 'https://feed.example/sub', update_interval: '6h' }
			],
			rule: [
				{ '.name': 'default', default: '1', dns_profile: 'dns_1', route: 'route_1' }
			]
		}, {
			subscription_nodes: () => ({ subscriptions: [ { id: 'sub_a', nodes: [ { id: 'sub_n1', name: 'Sub Node 1', type: 'trojan', server: 'sub.example', server_port: '443' } ] } ] })
		});
		const view = h.loadView('nodes.js');
		const data = await view.load();
		await view.render(data);
		const map = h.maps[0];

		assert.equal(map.sections.find((s) => s.sectiontype == 'wireguard_tunnel'), undefined,
			'nodes.js must not expose broken wireguard_tunnel section');

		const rSec = map.sections.find((s) => s.sectiontype == 'route');
		const subSec = map.sections.find((s) => s.sectiontype == 'subscription');
		const nSec = map.sections.find((s) => s.sectiontype == 'node');

		assert.equal(rSec.anonymous, false);
		assert.equal(rSec.autoIDs, true);
		assert.equal(subSec.anonymous, false);
		assert.equal(subSec.autoIDs, true);
		assert.equal(nSec.anonymous, false);
		assert.equal(nSec.autoIDs, true);
		assert.equal(rSec.options.find((o) => o.option == 'tunnel'), undefined, 'route must not expose tunnel option');

		// Named ID generation on Add
		const rAddRow = rSec.renderSectionAdd();
		assert.equal(rAddRow.querySelector('input').value, 'route_2');
		const nAddRow = nSec.renderSectionAdd();
		assert.equal(nAddRow.querySelector('input').value, 'node_2');
		const subAddRow = subSec.renderSectionAdd();
		assert.equal(subAddRow.querySelector('input').value, 'subscription_1');

		// System route deletion protection
		rSec.handleRemove('direct');
		rSec.handleRemove('block');
		assert.ok(h.uci.get('steer', 'direct'), 'direct route cannot be removed');
		assert.ok(h.uci.get('steer', 'block'), 'block route cannot be removed');
		const directRowActions = rSec.renderRowActions('direct');
		assert.equal(directRowActions.querySelector('.cbi-button-remove').disabled, true);
		const blockRowActions = rSec.renderRowActions('block');
		assert.equal(blockRowActions.querySelector('.cbi-button-remove').disabled, true);

		// System route disabling protection
		const rEnabled = rSec.options.find((o) => o.option == 'enabled');
		assert.equal(rEnabled.cfgvalue('direct'), '1');
		assert.equal(rEnabled.renderWidget('direct', 0, '1').querySelector('input').disabled, true);
		rEnabled.write('direct', '0');
		assert.equal(h.uci.get('steer', 'direct', 'enabled'), '1', 'direct cannot be disabled via write');
		rEnabled.remove('direct');
		assert.equal(h.uci.get('steer', 'direct', 'enabled'), '1', 'direct cannot be disabled via remove');

		// Fresh block ('0') can be enabled, then protected from disabling
		assert.equal(rEnabled.renderWidget('block', 0, '0').querySelector('input').disabled, false);
		rEnabled.write('block', '1');
		assert.equal(h.uci.get('steer', 'block', 'enabled'), '1');
		assert.equal(rEnabled.renderWidget('block', 0, '1').querySelector('input').disabled, true);
		rEnabled.write('block', '0');
		assert.equal(h.uci.get('steer', 'block', 'enabled'), '1', 'enabled block cannot be disabled');

		// System route kind mutation protection
		const rKind = rSec.options.find((o) => o.option == 'kind');
		assert.deepEqual(rKind.values.map((v) => v[0]), [ 'single' ]);
		assert.equal(rKind.formvalue('direct'), 'direct');
		assert.equal(rKind.renderWidget('direct', 0, 'direct').tag, 'div');
		rKind.write('direct', 'single');
		assert.equal(h.uci.get('steer', 'direct', 'kind'), 'direct');
		rKind.write('block', 'single');
		assert.equal(h.uci.get('steer', 'block', 'kind'), 'block');

		// Removal guard for referenced node, route, subscription
		nSec.handleRemove('node_1');
		assert.ok(h.uci.get('steer', 'node_1'), 'referenced node cannot be removed');
		assert.ok(h.notifications.at(-1).content.children[1].children[0].children[0].children[0].includes('Node'),
			'removal guard must map reference.option via issueOptionLabels');
		rSec.handleRemove('route_1');
		assert.ok(h.uci.get('steer', 'route_1'), 'referenced route cannot be removed');

		// Manual node supports all 14 uiSpec.node_types and essential protocol fields
		const nType = nSec.options.find((o) => o.option == 'type');
		assert.equal(nType.values.length, uiSpec.node_types.length);
		assert.equal(nType.values.find((v) => v[0] == 'shadowsocks')[1], 'Shadowsocks');
		for (const key of [
			'tls_server_name', 'insecure', 'alpn', 'utls_fingerprint',
			'reality_public_key', 'reality_short_id', 'flow',
			'transport', 'transport_path', 'transport_host', 'service_name',
			'obfs_type', 'obfs_password', 'up_mbps', 'down_mbps',
			'congestion_control', 'udp_relay_mode', 'private_key'
		]) {
			const opt = nSec.options.find((o) => o.option == key);
			assert.ok(opt, `node form must include ${key}`);
			assert.ok(opt.dependencies.length > 0, `node option ${key} must have .depends`);
		}

		await view.handleSaveApply(null, '1');
		assert.equal(h.applyCalls.length, 1, 'nodes.js handleSaveApply must call steer.apply');
	}

	// 3. settings.js checks
	{
		const h = createHarness({
			steer: [ { '.name': 'main', schema_version: '10', enabled: '1', log_level: 'warn' } ],
			bootstrap: [ { '.name': 'bootstrap', protocol: 'udp', server: '1.1.1.1', server_port: '53', strategy: 'prefer_ipv4' } ],
			dns_profile: [ { '.name': 'dns_1', enabled: '1', name: 'DoH', protocol: 'https', server: '1.1.1.1', server_port: '443', tls_server_name: 'cloudflare-dns.com', path: '/dns-query' } ],
			local_proxy: [ { '.name': 'proxy_1', enabled: '1', name: 'LAN', protocol: 'mixed', listen: '127.0.0.1', listen_port: '1090' } ],
			rule: [ { '.name': 'default', default: '1', dns_profile: 'dns_1', route: 'direct' } ]
		});
		const view = h.loadView('settings.js');
		await view.load();
		await view.render();
		const map = h.maps[0];

		const mainSec = map.sections.find((s) => s.sectiontype == 'steer');
		assert.ok(mainSec.options.find((o) => o.option == 'dns_cache_capacity'));
		assert.ok(mainSec.options.find((o) => o.option == 'speedtest_proxy'));
		assert.ok(mainSec.options.find((o) => o.option == 'infra_domain'));
		assert.equal(mainSec.options.find((o) => o.option == 'infra_domains'), undefined);
		const logOpt = mainSec.options.find((o) => o.option == 'log_level');
		assert.deepEqual(logOpt.values.map((v) => v[1]), [ 'Error', 'Warning', 'Info', 'Debug' ]);

		const bootSec = map.sections.find((s) => s.sectiontype == 'bootstrap');
		assert.deepEqual(bootSec.options.find((o) => o.option == 'protocol').values.map((v) => v[0]), [ 'udp', 'tcp' ]);
		assert.ok(bootSec.options.find((o) => o.option == 'strategy').values.some((v) => v[0] == 'ipv6_only'));

		const dnsSec = map.sections.find((s) => s.sectiontype == 'dns_profile');
		assert.equal(dnsSec.anonymous, false);
		assert.equal(dnsSec.autoIDs, true);
		assert.equal(dnsSec.renderSectionAdd().querySelector('input').value, 'dns_2');
		const dnsProto = dnsSec.options.find((o) => o.option == 'protocol');
		assert.deepEqual(dnsProto.values.map((v) => v[0]), [ 'udp', 'tcp', 'tls', 'https', 'quic', 'h3' ]);
		assert.ok(dnsSec.options.find((o) => o.option == 'domain_strategy').values.some((v) => v[0] == 'ipv6_only'));
		assert.ok(dnsSec.options.find((o) => o.option == 'tls_server_name'));
		assert.ok(dnsSec.options.find((o) => o.option == 'path'));
		assert.ok(dnsSec.options.find((o) => o.option == 'insecure'));
		dnsProto.write('dns_1', 'udp');
		assert.equal(h.uci.get('steer', 'dns_1', 'server_port'), '53');
		assert.equal(h.uci.get('steer', 'dns_1', 'tls_server_name'), undefined);
		assert.equal(h.uci.get('steer', 'dns_1', 'path'), undefined);

		const lpSec = map.sections.find((s) => s.sectiontype == 'local_proxy');
		assert.equal(lpSec.anonymous, false);
		assert.equal(lpSec.autoIDs, true);
		assert.equal(lpSec.renderSectionAdd().querySelector('input').value, 'proxy_2');
		assert.ok(lpSec.options.find((o) => o.option == 'username'));
		const pwOpt = lpSec.options.find((o) => o.option == 'password');
		assert.equal(pwOpt.password, true);

		await view.handleSaveApply(null, '1');
		assert.equal(h.applyCalls.length, 1, 'settings.js handleSaveApply must call steer.apply');
	}

	// 4. connections.js checks
	{
		const conns = [
			{ id: 'c1', host: 'example.com', destination_port: '443', network: 'TCP', source_ip: '192.168.1.10', rule: 'rule_set=steer-geosite-cn => route(steer-route-direct)', rule_payload: '', chains: [ 'steer-route-direct' ], download: 1024, upload: 512 },
			{ id: 'c2', host: 'other.com', destination_port: '443', network: 'UDP', source_ip: '192.168.1.11', rule: 'final', rule_payload: '', chains: [ 'steer-dns-dns_1-via-route_1' ], download: 100, upload: 50 }
		];
		let telemetryCalls = 0;
		const h = createHarness({
			route: [ { '.name': 'direct', kind: 'direct' }, { '.name': 'route_1', name: 'HK Route', kind: 'single' } ],
			dns_profile: [ { '.name': 'dns_1', name: 'Cloudflare DoH', protocol: 'https' } ]
		}, {
			telemetry: () => { telemetryCalls++; return { available: true, connections: conns }; }
		});
		const view = h.loadView('connections.js');
		const data = await view.load();
		const root = view.render(data);
		const buttons = findElements(root, (c) => c.tag == 'button');
		const refreshBtn = buttons.find((b) => b.children.includes('Refresh'));
		assert.ok(refreshBtn, 'connections toolbar must include a manual Refresh button');
		await refreshBtn.attributes.click({ currentTarget: refreshBtn });
		assert.equal(telemetryCalls, 2);

		const dds = findElements(root, (c) => c.tag == 'dd');
		const ddTexts = dds.map((d) => d.textContent);
		assert.ok(ddTexts.includes('geosite:cn'), `expected cleaned rule geosite:cn, got ${JSON.stringify(ddTexts)}`);

		const rows = findElements(root, (c) => c.tag == 'tr' && String(c.attributes?.class || '').includes('steer-conn-row'));
		rows[1].attributes.click();
		const dds2 = findElements(root, (c) => c.tag == 'dd').map((d) => d.textContent);
		assert.ok(dds2.includes('Default rule'), 'final rule must render as Default rule');
		assert.ok(dds2.includes('Cloudflare DoH (HK Route)'), 'steer-dns-* tag must map cleanly');
	}

	// 5. overview.js & rules.js checks
	{
		const h = createHarness({
			steer: [ { '.name': 'main', enabled: '1' } ],
			node: [ { '.name': 'cfg01node', type: 'socks', server: '1.2.3.4', server_port: '1080' } ],
			route: [
				{ '.name': 'direct', kind: 'direct' },
				{ '.name': 'block', kind: 'block', enabled: '0' },
				{ '.name': 'cfg01route', kind: 'single', node: 'cfg01node' }
			],
			dns_profile: [ { '.name': 'dns_1', protocol: 'udp', server: '1.1.1.1', server_port: '53' } ],
			rule: [ { '.name': 'default', default: '1', dns_profile: 'dns_1', route: 'cfg01route' } ]
		}, {
			overview_state: () => ({ active: { healthy: true } }),
			telemetry: () => ({ connections: [] })
		});

		const overviewView = h.loadView('overview.js');
		const ovData = await overviewView.load();
		const ovRoot = overviewView.render(ovData);
		const routeList = findElements(ovRoot, (c) => String(c.attributes?.class || '').includes('steer-route-list'))[0];
		const ovText = routeList.textContent;
		assert.ok(!ovText.includes('cfg01'), `overview must not leak raw cfg* IDs: ${ovText}`);
		assert.ok(ovText.includes('Single node'), `overview must localize route kind single: ${ovText}`);

		const rulesView = h.loadView('rules.js');
		const rulesData = await rulesView.load();
		await rulesView.render(rulesData);
		const rulesMap = h.maps[0];
		const bypassSec = rulesMap.sections.find((s) => s.sectiontype == 'steer');
		assert.ok(bypassSec.options.find((o) => o.option == 'bypass_source_cidr'));
		assert.ok(bypassSec.options.find((o) => o.option == 'bypass_dest_cidr'));
		const ruleSec = rulesMap.sections.find((s) => s.sectiontype == 'rule' && s.type == 'GridSection');
		const routeValues = ruleSec.options.find((o) => o.option == 'route').values.map((v) => v[1]).join(' | ');
		assert.ok(!routeValues.includes('cfg01'), `rules.js must not leak raw route/node IDs: ${routeValues}`);
	}

	console.log('LuCI 5-tab view syntax and contract checks passed');
}

runTests().catch((err) => {
	console.error(err.stack || err);
	process.exit(1);
});
