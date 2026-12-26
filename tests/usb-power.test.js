// Run with `node tests/usb-power.test.js`. No modem or USB hardware required.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const read = name => fs.readFileSync(path.join(__dirname, '../rootfs-overlay/www', name), 'utf8');
const app = read('u60/app.js');
const luci = new Function('baseclass', read('luci-static/resources/u60/power.js'))({ extend: x => x });

const functions = ['powerFlow', 'fmtPowerW', 'powerReading', 'fmtSysPowerLive'];
const bodies = functions.map(name => {
  const start = app.indexOf('  function ' + name + '(');
  assert.notEqual(start, -1, 'missing ' + name);
  return app.slice(start, app.indexOf('\n  }', start) + 4);
});
const spa = new Function(bodies.join('\n') + '\nreturn { ' + functions.join(',') + ' };')();

// 1. Standby reverse_charge_mode (>0) while USB charging must NOT report active OTG
const pc = {
  battery_pct: 35, mode: 'charging', charging: true, usb_online: true,
  voltage_mv: 3800, current_ma: 100, usb_power_w: 2.25, bat_power_w: 0.38,
  power_w: 2.25, reverse_charge_mode: 2, otg_out: false
};
assert.equal(luci.flow(pc).otg, false);
assert.equal(luci.flow(pc).label, '正在充电');
assert.equal(spa.powerFlow(pc).tag, '充电 ');

for (const format of [spa.fmtSysPowerLive, luci.detail]) {
  const out = format(pc);
  assert.match(out, /USB 输入 2\.25 W/);
  assert.match(out, /电池 \+0\.38 W \(\+100 mA \/ 3\.80 V\)/);
  assert.doesNotMatch(out, /OTG|快充供电/);
}

// 2. Transient negative battery current while USB charging keeps header stable while showing signed battery drain
const transient = { ...pc, current_ma: -120, bat_power_w: 0.46 };
assert.equal(spa.powerFlow(transient).tag, '充电 ');
assert.match(spa.fmtSysPowerLive(transient), /电池 -0\.46 W \(-120 mA \/ 3\.80 V\)/);
assert.match(luci.detail(transient), /电池 -0\.46 W \(-120 mA \/ 3\.80 V\)/);

// 3. Configurable charge limit (PR #32) is preserved in direct bypass mode
const care75 = {
  battery_pct: 75, mode: 'direct', charging: false, usb_online: true,
  chg_policy: 1, chg_limit: 75, voltage_mv: 4100, current_ma: 0,
  usb_power_w: 3.10, bat_power_w: 0.00, otg_out: false
};
assert.equal(luci.flow(care75).label, '旁路直供 (75% 保护)');
assert.equal(spa.powerFlow(care75).label, '旁路直供 (75% 保护)');

// 4. Genuine OTG reverse power output
const otg = {
  battery_pct: 82, mode: 'otg', otg_out: true, rev_chg_mode: 2,
  voltage_mv: 3950, current_ma: -2400, otg_power_w: 9.48, bat_power_w: 9.48
};
assert.equal(luci.flow(otg).otg, true);
assert.equal(luci.flow(otg).label, '18W 快充供电');
assert.match(luci.detail(otg), /OTG 估计输出 9\.48 W/);
assert.match(spa.fmtSysPowerLive(otg), /OTG 估计输出 9\.48 W/);
console.log('[OK] usb-power.test.js passed all assertions');
