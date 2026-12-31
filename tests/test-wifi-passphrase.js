// Run with Node.js 18+. Exercise the actual form checks without submitting a network change.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const www = path.join(__dirname, '../rootfs-overlay/www');
const luci = 'luci-static/resources/view/u60/';
const cases = [
  ['u60/app.js', 'mloKey', null],
  ['u60/app.js', 'key', 'encryption'],
  [luci + 'wifi.js', 'mKey', null],
  [luci + 'wifi.js', 'key', 'enc'],
  [luci + 'repeater.js', 'key', 'enc']
];

for (const [file, key, enc] of cases) {
  const js = fs.readFileSync(path.join(www, file), 'utf8');
  const lines = js.split('\n');
  const i = lines.findIndex(line => line.includes(key + 'Bytes ='));
  assert(i >= 0, file + ': missing byte count for ' + key);
  const guard = lines[i + 1].trim().match(/^if \((.*)\) \{$/);
  assert(guard, file + ': missing length check');
  const rejected = (value, mode = 'sae') => vm.runInNewContext(
    lines[i] + '\nBoolean(' + guard[1] + ')',
    { Blob, [key]: value, [enc]: mode }
  );

  for (const value of ['a'.repeat(7), 'a'.repeat(8), 'a'.repeat(63), 'a'.repeat(64),
    '測試中', '測'.repeat(21), '測'.repeat(22), '😀'.repeat(16),
    '例'.repeat(20) + 'abc', '例'.repeat(20) + 'abcd', ' 123456 ']) {
    const bytes = Buffer.byteLength(value, 'utf8');
    assert.equal(rejected(value), bytes < 8 || bytes > 63, file + ': ' + bytes);
  }
  if (enc) assert.equal(rejected('', 'none'), false);
  // An empty repeater key can reuse a saved profile.
  assert.equal(rejected(''), file !== luci + 'repeater.js');
  console.log('PASS', file, key);
}
