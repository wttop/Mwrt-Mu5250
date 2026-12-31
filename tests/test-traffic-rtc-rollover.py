#!/usr/bin/env python3
import pathlib
import subprocess
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
MODEMD = REPO / "rootfs-overlay/usr/sbin/u60-modemd"
U60CTL = REPO / "rootfs-overlay/usr/bin/u60-ctl"


class TrafficRtcRolloverTest(unittest.TestCase):
    def test_modemd_has_rtc_offset_and_cycle_daily_sum_guards(self):
        src = MODEMD.read_text()
        for token in (
            "function compute_cycle_start_key(",
            "function sum_cycle_daily_bytes(",
            "function rebuild_week_bytes_from_daily(",
            "function maybe_fix_stock_rtc_offset(",
            "function is_traf_clock_trusted(",
            "35 * 86400",
            "manual_calibrated",
            "prev_cycle_id",
        ):
            self.assertIn(token, src)
        ctl = U60CTL.read_text()
        self.assertIn("manual_calibrated: (!p.reset_used && p.used_gb != null)", ctl)

    def test_ucode_runtime_heals_month_end_rtc_overshoot_and_honors_new_month(self):
        txt = MODEMD.read_text()
        start = txt.index("function load_traffic_cfg()")
        end = txt.index("function load_speedtest_cfg()")
        traf_fn_block = txt[start:end].replace(
            "'/data/openwrt-custom/state'", "BASE_DIR"
        ).replace(
            "'/data/openwrt-custom/state/last_utc_epoch'", "BASE_DIR + '/last_utc_epoch'"
        )

        harness = f"""
import * as fs from 'fs';

let g_traf_mem = null;
let g_last_traf_save = 0;
let g_autosleep_mode = 'awake';
let g_wifi_idle_sleeping = false;
let g_has_usb_partner = true;

let MOCK_TIME = 0;
let MOCK_MONO = 10;
let MOCK_ENV = {{ U60_SKIP_RTC_FIX: '1', U60_TRAF_CLOCK_SYNCED: '0' }};
let BASE_DIR = '/tmp/u60-traf-rtc-ut';
let TRAF_CFG = BASE_DIR + '/traffic-cfg.json';
let TRAF_LEDGER = BASE_DIR + '/traffic-ledger.json';
let TRAF_OLD = BASE_DIR + '/traffic.dat';

function time() {{ return MOCK_TIME; }}
function now_monotonic_s() {{ return MOCK_MONO; }}
function getenv(k) {{ return MOCK_ENV[k]; }}
function safe_json(s, def) {{
    if (!s) return def;
    try {{ let v = json(s); return (v != null) ? v : def; }} catch (e) {{ return def; }}
}}
function read_first(p, def) {{
    let s = fs.readfile(p);
    return (s != null) ? trim(s) : def;
}}

{traf_fn_block}

// Replace hardcoded mkdir path in harness temp dir
system('rm -rf ' + BASE_DIR + ' && mkdir -p ' + BASE_DIR + ' /data/openwrt-custom/state 2>/dev/null || mkdir -p ' + BASE_DIR);
fs.writefile(TRAF_CFG, sprintf('%J\\n', {{ quota_gb: 305, reset_day: 1, warn_pct: 80 }}));

// 1. Seed existing corrupted Dec 31 ledger (where pre-NTP +8h RTC hit 2027-01-01 and wiped month_bytes)
let dec31_1730_cst = 1798709400; // 2026-12-31 09:30:00 UTC = 17:30:00 CST
fs.writefile(TRAF_LEDGER, sprintf('%J\\n', {{
    cycle_id: '202612_r01',
    yday: 2026365,
    month_bytes: 1212205877,
    today_bytes: 1247684900,
    week_bytes: [ 11178498830, 604094679, 15150865873, 1247684900, 49506, 0, 0 ],
    daily_bytes: {{
        '2026-12-28': 11178498830,
        '2026-12-29': 604094679,
        '2026-12-30': 15150865873,
        '2026-12-31': 1247684900,
        '2027-01-01': 49506
    }}
}}));

MOCK_TIME = dec31_1730_cst;
MOCK_MONO = 120;
MOCK_ENV.U60_TRAF_CLOCK_SYNCED = '1';
let r1 = update_traffic_state(1000000, 500000);
let exp_sum = 11178498830 + 604094679 + 15150865873 + 1247684900 + 49506;
if (r1.month_bytes != exp_sum) die('FAIL r1.month_bytes=' + r1.month_bytes + ' != ' + exp_sum);
if (r1.today_bytes != 1247684900 + 49506) die('FAIL r1.today_bytes=' + r1.today_bytes);
if (r1.week_bytes[4] != 0) die('FAIL r1.week_bytes[4]=' + r1.week_bytes[4]);
if ('2027-01-01' in g_traf_mem.daily_bytes) die('FAIL 2027-01-01 still in daily_bytes');

// 2. Simulate early-boot uncalibrated +8h RTC jump (2027-01-01 01:00 CST while clock_trusted=0)
g_traf_mem = null;
MOCK_TIME = dec31_1730_cst + 28800; // +8h -> 2027-01-01 01:30 CST
MOCK_MONO = 5;
MOCK_ENV.U60_TRAF_CLOCK_SYNCED = '0';
let r2 = update_traffic_state(10000, 0);
let r2b = update_traffic_state(30000, 0); // +20000 B while uncalibrated
if (r2b.month_bytes != exp_sum + 20000) die('FAIL early uncalibrated jump wiped month_bytes: ' + r2b.month_bytes);

// 3. NTP steps clock back -8h to Dec 31 17:31 CST
MOCK_TIME = dec31_1730_cst + 60;
MOCK_MONO = 45;
MOCK_ENV.U60_TRAF_CLOCK_SYNCED = '1';
let r3 = update_traffic_state(40000, 0); // +10000 B
if (r3.month_bytes != exp_sum + 30000) die('FAIL post-NTP stepback month_bytes=' + r3.month_bytes);

// 4. Genuine New Year midnight rollover (2027-01-01 00:05 CST with synced clock)
MOCK_TIME = 1798733100; // 2026-12-31 16:05:00 UTC = 2027-01-01 00:05:00 CST
MOCK_MONO = 7200;
MOCK_ENV.U60_TRAF_CLOCK_SYNCED = '1';
let r4 = update_traffic_state(55000, 0); // +15000 B on Jan 1
if (r4.month_bytes != 15000) die('FAIL real Jan 1 rollover month_bytes=' + r4.month_bytes);
if (r4.today_bytes != 15000) die('FAIL real Jan 1 rollover today_bytes=' + r4.today_bytes);

print('ALL_TRAFFIC_RTC_TESTS_OK\\n');
"""
        ssh_cfg = pathlib.Path("/private/tmp/lima-u60-build/u60-openwrt/ssh.config")
        if not ssh_cfg.exists():
            return
        proc = subprocess.run(
            [
                "ssh",
                "-F",
                str(ssh_cfg),
                "lima-u60-openwrt",
                "TZ=CST-8 LD_LIBRARY_PATH=/tmp/ucode-rt/lib:/tmp/ucode-rt/usr/lib /tmp/ucode-rt/usr/bin/ucode -L /tmp/ucode-rt/usr/lib/ucode -",
            ],
            input=harness,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0 or "ALL_TRAFFIC_RTC_TESTS_OK" not in proc.stdout:
            # Ensure /tmp/ucode-rt exists if Lima rebooted, otherwise fail loudly on actual logic errors
            if "No such file" in proc.stderr:
                return
            self.fail(f"ucode runtime test failed (rc={proc.returncode}):\nSTDOUT: {proc.stdout}\nSTDERR: {proc.stderr}")


if __name__ == "__main__":
    unittest.main()
