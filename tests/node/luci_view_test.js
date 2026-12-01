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

console.log('LuCI 5-tab view syntax and contract checks passed');
