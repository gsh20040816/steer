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
	const modals = [];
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
		showModal: (title, content) => modals.push({ title, content }),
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

	return { sections, uci, notifications, modals, applyCalls, maps, steer, loadView, origApply };
}

async function runTests() {
	// 1. CSS checks
	const css = fs.readFileSync(path.join(ROOT, 'luci-app-steer/htdocs/luci-static/resources/steer/steer.css'), 'utf8');
	assert.ok(!css.includes('divide-y'), 'steer.css must not contain invalid divide-y property');
	assert.ok(!/\.steer-inspector__dl\s+dd\s*\{[^}]*white-space\s*:\s*nowrap/.test(css),
		'steer.css .steer-inspector__dl dd must not force white-space: nowrap');
	assert.ok(!/\.steer-page\s*\{[^}]*max-width\s*:\s*1200px/.test(css),
		'steer.css .steer-page must expand to full screen width instead of capping at 1200px');
	assert.ok(/\.steer-conn-table\s*\{[^}]*table-layout\s*:\s*fixed/.test(css),
		'steer.css .steer-conn-table must use fixed layout to avoid left-side clipping');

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

	// 2b. nodes.js ordered candidate pool & UDP subset normalization
	{
		const h = createHarness({
			route: [
				{ '.name': 'direct', kind: 'direct' },
				{ '.name': 'block', enabled: '0', kind: 'block' },
				{ '.name': 'pool', enabled: '1', name: 'LAX Pool', kind: 'single', node: 'n_vless' }
			],
			node: [
				{ '.name': 'n_vless', enabled: '1', name: 'lax-01 Reality', type: 'vless', server: 'lax1.example', server_port: '443', uuid: '00000000-0000-4000-8000-000000000001' },
				{ '.name': 'n_hy2', enabled: '1', name: 'lax-01 Hysteria2', type: 'hysteria2', server: 'lax2.example', server_port: '443', password: 'pw', tls_server_name: 'lax2.example' },
				{ '.name': 'n_tuic', enabled: '1', name: 'lax-02 TUIC', type: 'tuic', server: 'lax3.example', server_port: '443', uuid: '00000000-0000-4000-8000-000000000002', password: 'pw', tls_server_name: 'lax3.example' },
				{ '.name': 'n_unused', enabled: '1', name: 'Unused Node', type: 'socks', server: 'unused.example', server_port: '1080' }
			],
			rule: [
				{ '.name': 'default', default: '1', dns_profile: 'dns_1', route: 'pool' }
			]
		});
		const view = h.loadView('nodes.js');
		const data = await view.load();
		await view.render(data);
		const map = h.maps[0];
		const rSec = map.sections.find((s) => s.sectiontype == 'route');
		const nSec = map.sections.find((s) => s.sectiontype == 'node');
		const primaryOpt = rSec.options.find((o) => o.option == 'nodes');
		const udpOpt = rSec.options.find((o) => o.option == 'udp_nodes');
		assert.ok(primaryOpt, 'route section must expose nodes pool option');
		assert.ok(udpOpt, 'route section must expose udp_nodes option');

		assert.deepEqual(primaryOpt.cfgvalue('pool'), [ 'n_vless' ]);
		assert.equal(primaryOpt.textvalue('pool'), 'lax-01 Reality');
		assert.deepEqual(udpOpt.cfgvalue('pool'), []);
		assert.equal(udpOpt.textvalue('pool'), 'Same as Primary');

		// Interactive pool editing: add 2 more primary nodes, reorder, suggest UDP-capable, normalize writes
		const pWidget = primaryOpt.renderWidget('pool', 0, primaryOpt.cfgvalue('pool'));
		const uWidget = udpOpt.renderWidget('pool', 0, udpOpt.cfgvalue('pool'));
		findElements(pWidget, (c) => c.tag == 'select')[0].attributes.change({ target: { value: 'n_hy2' } });
		findElements(pWidget, (c) => c.tag == 'select')[0].attributes.change({ target: { value: 'n_tuic' } });
		assert.deepEqual(primaryOpt.formvalue('pool'), [ 'n_vless', 'n_hy2', 'n_tuic' ]);

		// Move n_hy2 up to #1
		const items = findElements(pWidget, (c) => String(c.attributes?.class || '').includes('steer-pool-item'));
		const hy2UpBtn = findElements(items[1], (c) => c.tag == 'button' && c.title == 'Move up')[0];
		hy2UpBtn.attributes.click();
		assert.deepEqual(primaryOpt.formvalue('pool'), [ 'n_hy2', 'n_vless', 'n_tuic' ]);

		// UDP choices must be strictly restricted to primary nodes (never n_unused)
		const uOptions = findElements(uWidget, (c) => c.tag == 'option').map((o) => o.attributes.value).filter(Boolean);
		assert.deepEqual(new Set(uOptions), new Set([ 'n_hy2', 'n_vless', 'n_tuic' ]));
		assert.ok(!uOptions.includes('n_unused'), 'udp_nodes choices must be restricted to primary nodes');
		const uOptgroups = findElements(uWidget, (c) => c.tag == 'optgroup').map((g) => g.attributes.label);
		assert.deepEqual(uOptgroups, [ 'UDP-capable (Suggested)', 'Other primary nodes' ]);

		// One-click Suggest UDP-capable selects hysteria2 & tuic in primary order
		const suggestBtn = findElements(uWidget, (c) => c.tag == 'button' && c.children.includes('Suggest UDP-capable'))[0];
		assert.ok(suggestBtn, 'Suggest UDP-capable button must appear when primary has UDP-capable nodes');
		suggestBtn.attributes.click();
		assert.deepEqual(udpOpt.formvalue('pool'), [ 'n_hy2', 'n_tuic' ]);

		// Write 2+ nodes -> list nodes / list udp_nodes, unset singular node / udp_node
		primaryOpt.write('pool', primaryOpt.formvalue('pool'));
		udpOpt.write('pool', udpOpt.formvalue('pool'));
		assert.equal(h.uci.get('steer', 'pool', 'node'), undefined);
		assert.deepEqual(h.uci.get('steer', 'pool', 'nodes'), [ 'n_hy2', 'n_vless', 'n_tuic' ]);
		assert.equal(h.uci.get('steer', 'pool', 'udp_node'), undefined);
		assert.deepEqual(h.uci.get('steer', 'pool', 'udp_nodes'), [ 'n_hy2', 'n_tuic' ]);
		assert.equal(primaryOpt.textvalue('pool'), 'lax-01 Hysteria2 +2');
		assert.equal(udpOpt.textvalue('pool'), 'UDP: lax-01 Hysteria2 +1');

		// Removal guard must protect nodes referenced in list nodes / list udp_nodes
		nSec.handleRemove('n_tuic');
		assert.ok(h.uci.get('steer', 'n_tuic'), 'node referenced in list nodes/udp_nodes cannot be removed');

		// Removing a primary node prunes it from live UDP subset
		const items2 = findElements(pWidget, (c) => String(c.attributes?.class || '').includes('steer-pool-item'));
		const tuicRemoveBtn = findElements(items2[2], (c) => c.tag == 'button' && c.title == 'Remove')[0];
		tuicRemoveBtn.attributes.click();
		assert.deepEqual(primaryOpt.formvalue('pool'), [ 'n_hy2', 'n_vless' ]);
		assert.deepEqual(udpOpt.formvalue('pool'), [ 'n_hy2' ]);

		// Normalizing 1 node -> option node/udp_node + unset list; 0 UDP -> unset both
		primaryOpt.write('pool', [ 'n_vless' ]);
		assert.equal(h.uci.get('steer', 'pool', 'node'), 'n_vless');
		assert.equal(h.uci.get('steer', 'pool', 'nodes'), undefined);
		udpOpt.write('pool', [ 'n_hy2' ]);
		assert.equal(h.uci.get('steer', 'pool', 'udp_node'), 'n_hy2');
		assert.equal(h.uci.get('steer', 'pool', 'udp_nodes'), undefined);
		assert.equal(udpOpt.textvalue('pool'), 'UDP: lax-01 Hysteria2');
		udpOpt.write('pool', []);
		assert.equal(h.uci.get('steer', 'pool', 'udp_node'), undefined);
		assert.equal(h.uci.get('steer', 'pool', 'udp_nodes'), undefined);
		assert.equal(udpOpt.textvalue('pool'), 'Same as Primary');
	}

	// 2c. nodes.js import, export, speedtest & subscription nodes restoration checks
	{
		const speedtestCalls = [];
		const routeSpeedtestCalls = [];
		const subNodeSetCalls = [];
		const subCleanCalls = [];
		const h = createHarness({
			route: [
				{ '.name': 'direct', kind: 'direct' },
				{ '.name': 'route_1', enabled: '1', name: 'HK Route', kind: 'single', node: 'node_1' }
			],
			node: [
				{ '.name': 'node_1', enabled: '1', name: 'HK VLESS', type: 'vless', server: 'hk.example', server_port: '443', uuid: '00000000-0000-4000-8000-000000000001' },
				{ '.name': 'node_2', enabled: '1', name: 'SG SS', type: 'shadowsocks', server: 'sg.example', server_port: '8388', password: 'pw' }
			],
			subscription: [
				{ '.name': 'sub_a', enabled: '1', name: 'Feed A', url: 'https://feed.example/sub', update_interval: '6h' }
			]
		}, {
			access: () => true,
			probe_results: () => ({
				latest_results: [
					{ scope: 'nodes', object_id: 'node_1', kind: 'connect', ok: true, tested_at: '2026-12-01T12:00:00Z', summary: '42 ms', metric_value: 42 },
					{ scope: 'nodes', object_id: 'node_2', kind: 'connect', ok: true, tested_at: '2026-12-01T12:00:00Z', summary: '18 ms', metric_value: 18 },
					{ scope: 'routes', object_id: 'route_1', kind: 'connect', ok: true, tested_at: '2026-12-01T12:00:00Z', summary: '55 ms', metric_value: 55 }
				]
			}),
			subscriptions: () => ({
				subscriptions: [ { id: 'sub_a', current: 1, stale: [ { id: 'sub_stale', name: 'Old Sub Node' } ], skipped: 0 } ]
			}),
			subscription_nodes: () => ({
				subscriptions: [ {
					id: 'sub_a',
					nodes: [
						{ id: 'sub_n1', name: 'Sub Node 1', type: 'trojan', server: 'sub.example', server_port: '443', enabled: true, manual_copy: { name: 'Sub Node 1', type: 'trojan', server: 'sub.example', server_port: '443', password: 'pw' } },
						{ id: 'sub_stale', name: 'Old Sub Node', type: 'vless', server: 'old.example', server_port: '443', enabled: false, pinned_stale: true }
					]
				} ]
			}),
			node_import: (doc) => ({
				ok: true,
				nodes: doc.includes('vless://') ? [ { name: 'Imported VLESS', type: 'vless', server: 'imp.example', server_port: 443, uuid: '11111111-1111-4111-8111-111111111111' } ] : [],
				skipped: 0
			}),
			node_export: (node) => ({ ok: true, uri: `vless://exported#${node}` }),
			node_speedtest: (node, download) => {
				speedtestCalls.push([ node, !!download ]);
				return { scope: 'nodes', object_id: node, kind: download ? 'download' : 'connect', ok: true, tested_at: '2026-12-01T12:01:00Z', summary: download ? '88.5 Mbps' : '25 ms', metric_value: download ? 88.5 : 25 };
			},
			route_speedtest: (route, download) => {
				routeSpeedtestCalls.push([ route, !!download ]);
				return { scope: 'routes', object_id: route, kind: download ? 'download' : 'connect', ok: true, tested_at: '2026-12-01T12:01:00Z', summary: download ? '72.0 Mbps' : '31 ms', metric_value: download ? 72.0 : 31 };
			},
			subscription_node_set: (id, node, enabled) => {
				subNodeSetCalls.push([ id, node, enabled ]);
				return {
					ok: true,
					subscriptions: [ {
						id,
						nodes: [
							{ id: node, name: 'Sub Node 1', type: 'trojan', server: 'sub.example', server_port: '443', enabled },
							{ id: 'sub_stale', name: 'Old Sub Node', type: 'vless', server: 'old.example', server_port: '443', enabled: false, pinned_stale: true }
						]
					} ]
				};
			},
			subscription_clean: (id, node) => {
				subCleanCalls.push([ id, node ]);
				return { ok: true };
			}
		});
		const view = h.loadView('nodes.js');
		const data = await view.load();
		const root = await view.render(data);
		const map = h.maps[0];
		const rSec = map.sections.find((s) => s.sectiontype == 'route');
		const nSec = map.sections.find((s) => s.sectiontype == 'node');

		// Route speedtest options & execution
		const rConnOpt = rSec.options.find((o) => o.option == '_route_connect_test');
		const rDownOpt = rSec.options.find((o) => o.option == '_route_download_test');
		assert.ok(rConnOpt && rDownOpt, 'route section must expose connect and download speedtest buttons');
		const rConnWidget = rConnOpt.renderWidget('route_1', 0, null);
		const rConnBtn = findElements(rConnWidget, (c) => c.tag == 'button')[0];
		await rConnOpt.onclick({ currentTarget: rConnBtn }, 'route_1');
		assert.deepEqual(routeSpeedtestCalls[0], [ 'route_1', false ]);

		// Manual node speedtest & export options
		const nConnOpt = nSec.options.find((o) => o.option == '_connect_speedtest');
		const nDownOpt = nSec.options.find((o) => o.option == '_download_speedtest');
		const nExportOpt = nSec.options.find((o) => o.option == '_export_link');
		assert.ok(nConnOpt && nDownOpt && nExportOpt, 'node section must expose speedtest and export options');
		const nDownWidget = nDownOpt.renderWidget('node_1', 0, null);
		const nDownBtn = findElements(nDownWidget, (c) => c.tag == 'button')[0];
		const nDownOut = findElements(nDownWidget, (c) => c.tag == 'small')[0];
		assert.equal(nDownOut.style.display, 'none', 'untested probe cell must stay clean without verbose text');
		await nDownOpt.onclick({ currentTarget: nDownBtn }, 'node_1');
		assert.deepEqual(speedtestCalls[0], [ 'node_1', true ]);
		assert.equal(nDownOut.textContent, '88.5 Mbps');
		assert.equal(nDownBtn.textContent, 'Test', 'button label must remain concise and not duplicate metric');
		await nExportOpt.onclick({}, 'node_1');
		assert.equal(h.modals.at(-1).title, 'Export Node link');

		// Node sort ordering places faster node_2 (18ms) before node_1 (42ms)
		assert.deepEqual(view.sortNodeSectionIDs([ 'node_1', 'node_2' ], 'connect', 'best_first', data[4]), [ 'node_2', 'node_1' ]);

		// Import dialog flow saves parsed node to UCI
		const buttons = findElements(root, (c) => c.tag == 'button');
		const importBtn = buttons.find((b) => b.children.includes('Import nodes'));
		assert.ok(importBtn && !importBtn.disabled, 'Import nodes button must be enabled with permission');
		importBtn.attributes.click({ preventDefault: () => {} });
		const importModal = h.modals.at(-1);
		assert.equal(importModal.title, 'Import nodes');
		const textarea = findElements({ children: importModal.content }, (c) => c.tag == 'textarea')[0];
		textarea.value = 'vless://11111111-1111-4111-8111-111111111111@imp.example:443#Imported';
		const previewBtn = findElements({ children: importModal.content }, (c) => c.tag == 'button' && c.children.includes('Parse and preview'))[0];
		await previewBtn.attributes.click({ preventDefault: () => {} });
		const saveImportBtn = findElements({ children: importModal.content }, (c) => c.tag == 'button' && c.children.includes('Import into pending configuration'))[0];
		await saveImportBtn.attributes.click({ preventDefault: () => {}, currentTarget: saveImportBtn });
		assert.ok(h.uci.sections('steer', 'node').some((n) => n.name == 'Imported VLESS'), 'imported node must be written to UCI');

		// Subscription nodes panel: enable/disable, clean stale, copy to manual
		const subPanelBtns = findElements(root, (c) => c.tag == 'button');
		const disableSubBtn = subPanelBtns.find((b) => b.children.includes('Disable'));
		assert.ok(disableSubBtn, 'subscription node row must show Disable action');
		await disableSubBtn.attributes.click();
		assert.deepEqual(subNodeSetCalls[0], [ 'sub_a', 'sub_n1', false ]);

		const cleanSubBtn = findElements(root, (c) => c.tag == 'button' && c.children.includes('Clean up'))[0];
		assert.ok(cleanSubBtn, 'stale subscription node row must show Clean up action');
		await cleanSubBtn.attributes.click();
		assert.deepEqual(subCleanCalls[0], [ 'sub_a', 'sub_stale' ]);

		const copySubBtn = findElements(root, (c) => c.tag == 'button' && c.children.includes('Copy to my nodes'))[0];
		assert.ok(copySubBtn, 'subscription node row must show Copy to my nodes action');
		await copySubBtn.attributes.click();
		assert.ok(h.uci.sections('steer', 'node').some((n) => n.name == 'Sub Node 1'), 'copied subscription node must be added to manual UCI nodes');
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
		const settingsRoot = await view.render();
		assert.ok(String(settingsRoot.attributes?.class || '').includes('steer-page'), 'settings.js must wrap in .steer-page');
		assert.ok(findElements(settingsRoot, (c) => String(c.attributes?.class || '').includes('steer-header')).length > 0,
			'settings.js must render unified .steer-header');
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

	// 4b. connections.js Phase 2 pool & UDP tag mapping checks
	{
		const conns = [
			{ id: 'c1', host: 'tcp.example', destination_port: '443', network: 'TCP', source_ip: '192.168.1.10', rule: 'final', rule_payload: '', chains: [ 'steer-route-pool', 'steer-route-pool-auto', 'steer-route-pool-node-n1' ], download: 512, upload: 256 },
			{ id: 'c2', host: 'udp.example', destination_port: '443', network: 'UDP', source_ip: '192.168.1.11', rule: 'final', rule_payload: '', chains: [ 'steer-route-pool-udp', 'steer-route-pool-udp-auto', 'steer-route-pool-udp-node-u1' ], download: 256, upload: 128 }
		];
		const h = createHarness({
			node: [
				{ '.name': 'n1', name: 'lax-01 Reality', type: 'vless' },
				{ '.name': 'u1', name: 'lax-01 Hysteria2', type: 'hysteria2' },
				{ '.name': 'u2', name: 'lax-02 Hysteria2', type: 'hysteria2' }
			],
			route: [
				{ '.name': 'direct', kind: 'direct' },
				{ '.name': 'pool', name: 'LAX Pool', kind: 'single', nodes: [ 'n1', 'u1', 'u2' ], udp_nodes: [ 'u1', 'u2' ] }
			]
		}, {
			telemetry: () => ({ available: true, connections: conns })
		});
		const view = h.loadView('connections.js');
		const data = await view.load();
		const root = view.render(data);
		const dds1 = findElements(root, (c) => c.tag == 'dd').map((d) => d.textContent);
		assert.ok(dds1.includes('LAX Pool → Auto (Best) → lax-01 Reality'), `expected mapped primary pool chain, got ${JSON.stringify(dds1)}`);
		const rows = findElements(root, (c) => c.tag == 'tr' && String(c.attributes?.class || '').includes('steer-conn-row'));
		rows[1].attributes.click();
		const dds2 = findElements(root, (c) => c.tag == 'dd').map((d) => d.textContent);
		assert.ok(dds2.includes('LAX Pool (UDP) → Auto (UDP) → lax-01 Hysteria2'), `expected mapped UDP pool chain, got ${JSON.stringify(dds2)}`);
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
		const ovButtons = findElements(ovRoot, (c) => c.tag == 'button');
		assert.ok(ovButtons.some((b) => b.children.includes('Speedtest Probe')), 'overview must include Speedtest Probe button');

		const rulesView = h.loadView('rules.js');
		const rulesData = await rulesView.load();
		const rulesRoot = await rulesView.render(rulesData);
		assert.ok(String(rulesRoot.attributes?.class || '').includes('steer-page'), 'rules.js must wrap in .steer-page');
		assert.ok(findElements(rulesRoot, (c) => String(c.attributes?.class || '').includes('steer-header')).length > 0,
			'rules.js must render unified .steer-header');
		const rulesMap = h.maps[0];
		const bypassSec = rulesMap.sections.find((s) => s.sectiontype == 'steer');
		assert.ok(bypassSec.options.find((o) => o.option == 'bypass_source_cidr'));
		assert.ok(bypassSec.options.find((o) => o.option == 'bypass_dest_cidr'));
		const bypassPortRangeOpt = bypassSec.options.find((o) => o.option == 'bypass_port_range');
		assert.ok(bypassPortRangeOpt && bypassPortRangeOpt.validate('main', '30000:31000') === true);
		const ruleSec = rulesMap.sections.find((s) => s.sectiontype == 'rule' && s.type == 'GridSection');
		const routeValues = ruleSec.options.find((o) => o.option == 'route').values.map((v) => v[1]).join(' | ');
		assert.ok(!routeValues.includes('cfg01'), `rules.js must not leak raw route/node IDs: ${routeValues}`);
		const portRangeOpt = ruleSec.options.find((o) => o.option == 'port_range');
		assert.ok(portRangeOpt, 'rules.js must expose port_range option');
		assert.equal(portRangeOpt.validate('r1', '30000:31000'), true);
		assert.notEqual(portRangeOpt.validate('r1', '30000'), true);
		assert.notEqual(portRangeOpt.validate('r1', '31000:30000'), true);
	}

	// 5b. overview.js live selector hot-switch checks
	{
		const selectCalls = [];
		let currentPrimary = 'steer-route-pool-auto';
		let currentUDP = 'steer-route-pool-udp-node-u1';
		let telemetryFetches = 0;
		const h = createHarness({
			steer: [ { '.name': 'main', enabled: '1' } ],
			node: [
				{ '.name': 'n1', name: 'lax-01 Reality', type: 'vless', server: '1.1.1.1', server_port: '443' },
				{ '.name': 'n2', name: 'lax-02 Reality', type: 'vless', server: '2.2.2.2', server_port: '443' },
				{ '.name': 'u1', name: 'lax-01 Hysteria2', type: 'hysteria2', server: '3.3.3.3', server_port: '443' },
				{ '.name': 'u2', name: 'lax-02 Hysteria2', type: 'hysteria2', server: '4.4.4.4', server_port: '443' }
			],
			route: [
				{ '.name': 'direct', kind: 'direct' },
				{ '.name': 'single_only', name: 'Single Route', kind: 'single', node: 'n1' },
				{ '.name': 'pool', name: 'LAX Pool', kind: 'single', nodes: [ 'n1', 'n2', 'u1', 'u2' ], udp_nodes: [ 'u1', 'u2' ] }
			]
		}, {
			overview_state: () => ({ active: { healthy: true } }),
			telemetry: () => {
				telemetryFetches++;
				return {
					connections: [],
					proxies: {
						'steer-route-single_only': { name: 'steer-route-single_only', type: 'VLESS' },
						'steer-route-pool': {
							name: 'steer-route-pool',
							type: 'Selector',
							now: currentPrimary,
							all: [ 'steer-route-pool-node-n1', 'steer-route-pool-node-n2', 'steer-route-pool-auto' ]
						},
						'steer-route-pool-auto': {
							name: 'steer-route-pool-auto',
							type: 'URLTest',
							now: 'steer-route-pool-node-n1',
							all: [ 'steer-route-pool-node-n1', 'steer-route-pool-node-n2' ]
						},
						'steer-route-pool-udp': {
							name: 'steer-route-pool-udp',
							type: 'Selector',
							now: currentUDP,
							all: [ 'steer-route-pool-udp-node-u1', 'steer-route-pool-udp-node-u2', 'steer-route-pool-udp-auto' ]
						}
					}
				};
			},
			select_proxy: (group, target) => {
				selectCalls.push([ group, target ]);
				if (target == 'steer-route-pool-node-n2') {
					currentPrimary = target;
					return { ok: true };
				}
				return { ok: false, error: 'switch rejected' };
			},
			delay_test: (group, target) => ({
				ok: true,
				group,
				target,
				delays: group == 'steer-route-pool'
					? { 'steer-route-pool-node-n1': 42, 'steer-route-pool-node-n2': 89 }
					: { 'steer-route-pool-udp-node-u1': 31 }
			}),
			diff: () => ({
				ok: true,
				has_active: true,
				has_changes: true,
				will_restart: true,
				changes: [ { section: 'routes', action: 'modified', name: 'Pool', fields: [ 'nodes' ] } ]
			})
		});

		const overviewView = h.loadView('overview.js');
		const ovData = await overviewView.load();
		const ovRoot = overviewView.render(ovData);
		const selects = findElements(ovRoot, (c) => c.tag == 'select');
		assert.equal(selects.length, 2, 'only selector groups with all.length > 1 render inline selects');

		const [ primarySelect, udpSelect ] = selects;
		assert.equal(primarySelect.value, 'steer-route-pool-auto');
		assert.deepEqual(
			primarySelect.children.map((o) => [ o.attributes.value, o.textContent ]),
			[
				[ 'steer-route-pool-node-n1', 'lax-01 Reality' ],
				[ 'steer-route-pool-node-n2', 'lax-02 Reality' ],
				[ 'steer-route-pool-auto', 'Auto (Best)' ]
			]
		);
		assert.equal(udpSelect.value, 'steer-route-pool-udp-node-u1');
		assert.deepEqual(
			udpSelect.children.map((o) => [ o.attributes.value, o.textContent ]),
			[
				[ 'steer-route-pool-udp-node-u1', 'lax-01 Hysteria2' ],
				[ 'steer-route-pool-udp-node-u2', 'lax-02 Hysteria2' ],
				[ 'steer-route-pool-udp-auto', 'Auto (UDP)' ]
			]
		);

		const fetchesBefore = telemetryFetches;
		primarySelect.value = 'steer-route-pool-node-n2';
		await primarySelect.attributes.change({ target: primarySelect });
		await new Promise((resolve) => setImmediate(resolve));
		assert.deepEqual(selectCalls[0], [ 'steer-route-pool', 'steer-route-pool-node-n2' ]);
		assert.ok(telemetryFetches > fetchesBefore, 'successful select_proxy refreshes telemetry');
		assert.equal(primarySelect.value, 'steer-route-pool-node-n2');

		// Failed select_proxy reverts selection and notifies user
		udpSelect.value = 'steer-route-pool-udp-auto';
		await udpSelect.attributes.change({ target: udpSelect });
		await new Promise((resolve) => setImmediate(resolve));
		assert.equal(udpSelect.value, 'steer-route-pool-udp-node-u1', 'failed select_proxy must revert to previous selection');
		assert.equal(h.notifications.at(-1).level, 'danger');

		// Test Delays button runs delay_test and updates option labels with ms
		const delayBtn = findElements(ovRoot, (c) => c.tag == 'button' && c.textContent == 'Test Delays')[0];
		assert.ok(delayBtn, 'Test Delays button should exist in Active Routes header');
		await delayBtn.attributes.click();
		await new Promise((resolve) => setImmediate(resolve));
		assert.ok(
			primarySelect.children.some((o) => o.textContent == 'lax-01 Reality · 42 ms'),
			'delay_test results must render inline on route selector options'
		);
	}

	console.log('LuCI 5-tab view syntax and contract checks passed');
}

runTests().catch((err) => {
	console.error(err.stack || err);
	process.exit(1);
});
