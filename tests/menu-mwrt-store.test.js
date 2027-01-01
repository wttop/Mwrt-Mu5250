// Run with `node tests/menu-mwrt-store.test.js`. No router or browser required.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(
  path.join(__dirname, '../rootfs-overlay/www/luci-static/resources/menu-mwrt.js'),
  'utf8'
);

function extractMethod(startMarker, endMarker) {
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert(start >= 0 && end > start, 'missing ' + startMarker.trim());
  let body = source.slice(start, end).trimEnd();
  if (body.endsWith(','))
    body = body.slice(0, -1);
  return body;
}

const method = extractMethod('\tbuildSidebarCategories(', '\n\tbuildCommonCategories(');
const CATEGORY_STYLE = {
  status: {}, modem: {}, system: {}, services: {}, store: {}, network: {}
};
const ADVANCED_ONLY_CHILDREN = {
  status: {}, system: { startup: 1, crontab: 1, mounts: 1 }, network: {}
};
const L = {
  env: { dispatchpath: [] },
  url: (...parts) => '/' + parts.join('/')
};
const ui = {
  menu: {
    getChildren(node) {
      return Object.entries(node.children || {})
        .filter(([, child]) => child.satisfied && Object.prototype.hasOwnProperty.call(child, 'title'))
        .map(([name, child]) => Object.assign(child, { name }))
        .sort((a, b) => (a.order ?? 1000) - (b.order ?? 1000) || a.name.localeCompare(b.name));
    }
  }
};
const buildSidebarCategories = new Function(
  'ui', 'L', '_', 'CATEGORY_STYLE', 'ADVANCED_ONLY_CHILDREN',
  `return ({ ${method} }).buildSidebarCategories;`
)(ui, L, value => value, CATEGORY_STYLE, ADVANCED_ONLY_CHILDREN);

function menuTree(withIStore) {
  const children = {
    status: { title: 'Status', order: 10, satisfied: true, children: {} },
    system: {
      title: 'System', order: 20, satisfied: true,
      children: {
        'package-manager': {
          title: 'Software', order: 30, satisfied: true,
          action: { type: 'view', path: 'package-manager' }
        }
      }
    },
    services: { title: 'Services', order: 40, satisfied: true, children: {} },
    network: { title: 'Network', order: 60, satisfied: true, children: {} }
  };
  if (withIStore) {
    children.store = {
      title: 'iStore', order: 31, satisfied: true,
      action: { type: 'call', module: 'luci.controller.store', function: 'redirect_index' },
      children: {}
    };
  }
  return { children: { admin: { title: 'Administration', satisfied: true, children } } };
}

function render(withIStore, dispatchpath, advanced = false) {
  L.env.dispatchpath = ['admin', ...dispatchpath];
  return buildSidebarCategories.call(
    {},
    menuTree(withIStore).children.admin,
    advanced
  );
}

// iStore is exposed independently, and the system package manager remains reachable.
let groups = render(true, ['store', 'pages']);
let store = groups.find(group => group.key === 'store');
assert(store, 'missing store sidebar entry');
assert.equal(store.name, 'store');
assert.equal(store.title, 'iStore');
assert.equal(store.href, '/admin/store');
assert.equal(store.direct, true);
assert.equal(store.isCurrent, true);
assert(groups.findIndex(group => group.key === 'store') <
  groups.findIndex(group => group.key === 'network'));

let system = groups.find(group => group.key === 'system');
let packageManager = system.children.find(child => child.name === 'package-manager');
assert(packageManager, 'iStore mode should keep the package manager under System');
assert.equal(packageManager.href, '/admin/system/package-manager');

// Navigating to Software highlights it inside System instead of hiding it.
groups = render(true, ['system', 'package-manager']);
assert.equal(groups.find(group => group.key === 'store').isCurrent, false);
system = groups.find(group => group.key === 'system');
assert.equal(system.isCurrent, true);
packageManager = system.children.find(child => child.name === 'package-manager');
assert.equal(packageManager.active, true);

// Other pages still show iStore without marking it as the current category.
store = render(true, ['status', 'overview']).find(group => group.key === 'store');
assert.equal(store.isCurrent, false);

// Advanced navigation keeps both entries.
groups = render(true, ['store', 'pages'], true);
assert.equal(groups.find(group => group.key === 'store').name, 'store');
assert(groups.find(group => group.key === 'system').children
  .some(child => child.name === 'package-manager'));

// Without iStore, preserve the original package-manager fallback behavior.
groups = render(false, ['system', 'package-manager']);
store = groups.find(group => group.key === 'store');
assert.equal(store.name, 'package-manager');
assert.equal(store.href, '/admin/system/package-manager');
assert.equal(store.isCurrent, true);
system = groups.find(group => group.key === 'system');
assert(!system.children.some(child => child.name === 'package-manager'));

console.log('[OK] menu-mwrt-store.test.js passed all assertions');
