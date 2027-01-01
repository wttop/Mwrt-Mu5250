#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the actual apn-set/apn-sync handlers in an isolated state directory."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

CTL = Path(__file__).resolve().parents[1] / "rootfs-overlay/usr/bin/u60-ctl"
source = CTL.read_text()
A, B = "11111111111111111111", "22222222222222222222"
AUTO = dict(mode="auto", apn="", pdp_type="IPV4V6", auth="NONE", username="", password="")
MANUAL = dict(AUTO, mode="manual", apn="private.example")
LEGACY = dict(AUTO, iccid=B, sim_profiles={A: MANUAL})
SAVED = dict(apn="carrier.example", pdp_type="IPV4V6", token=B, applied=MANUAL)
RESET = dict(AUTO, reset_profile=True)


def section(start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


fixture = r'''
import * as fs from 'fs';
const APN_CFG = './cfg', LAST_APN_SIM = './last', MY_PID = 'fixture';
let test = ARGV[2], cmd = ARGV[0], apn = 'private.example', slot = test == 'internal' ? 'internal' : 'external';
if (test == 'blank') apn = '';
if (test == 'reserved') apn = 'ims.mnc001';
function readActiveSimIdentity(fast) { return {iccid: '22222222222222222222', slot, carrier: 'test'}; }
function simToken(s) { return test == 'swap' ? '33333333333333333333' : '22222222222222222222'; }
function sq(s) { return s; }
function safe_json_obj(s) { return s ? json(s) : {}; }
function trigger_slow_refresh() {}
function spawn_detached(s, p) { fs.writefile('restart', 'yes'); return 0; }
function plmnAT(s) { return test == 'timeout' ? '' : `+CGDCONT: 1,"IPV4V6","${apn}"`; }
function sh(s) {
    if (s == '/usr/sbin/u60-sim current') return slot;
    if (index(s,'uim-read-ef') >= 0) return '';
    if (index(s,'--wds-get-lte-attach') >= 0) return "Current list: '1'";
    if (index(s,'--wds-get-profile-list') >= 0) {
        let role = test == 'protected' ? 'ims' : 'default';
        return `[1] 3gpp\nAPN: '${apn}'\nAPN type: '${role}'\nPDP context number: '1'\nAPN disabled: 'no'`;
    }
    if (index(s, '--wds-modify-profile') >= 0) {
        let m = match(s, /--wds-modify-profile=3gpp,1,apn=([^,]*),pdp-type=IPV4V6/);
        if (!m) die('unexpected profile write');
        fs.writefile('write', m[1] + '\n');
        if (test == 'failed') return '';
        apn = m[1];
        return 'APN_WRITE_OK';
    }
    die('Unexpected command');
}
'''
fixture += section("function apnProfilePlan(", "function readNasMode(")
fixture += section("function decodeEfIccid(", "function simCarrierFromSlot(")
fixture += section("function normalizeApnEntry(", "function changeMode(")
handlers = section("} else if (cmd == 'apn-sync')", "} else if (cmd == 'modem-bands')")
fixture += "if (false) {\n" + handlers.replace("/tmp/", "./").replace("/data/openwrt-custom/state/", "./") + "}\n"


def run(case="", cfg=LEGACY, payload=RESET, cmd="apn-set"):
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "cfg").write_text(json.dumps(cfg))
        (d / "fixture.uc").write_text(fixture)
        args = [cmd, json.dumps(payload) if cmd == "apn-set" else "--consume-reattach", case]
        # apn-sync treats ARGV[2] as a possible previous ICCID. Case labels are not ICCIDs.
        out = subprocess.run(["ucode", "fixture.uc", *args], cwd=d, text=True, capture_output=True, timeout=5)
        if not out.stdout.strip():
            raise RuntimeError(out.stderr)
        get = lambda p: (d / p).read_text() if (d / p).exists() else None
        return json.loads(out.stdout), json.loads(get("cfg")), get("write"), json.loads(get("last") or "{}")


class TestAuto(unittest.TestCase):
    def test_reset_orphan(self):
        reply, cfg, write, last = run()
        self.assertEqual(write, "\n")
        self.assertEqual(reply["apply"], "pending")
        self.assertNotIn("profile_restore", cfg)
        self.assertEqual(cfg["sim_profiles"][A]["apn"], MANUAL["apn"])
        self.assertEqual(last["pending_reattach_iccid"], B)

    def test_auto_without_explicit_reset_preserves_native(self):
        self.assertIsNone(run(payload=AUTO)[2])
        self.assertIsNone(run(cmd="apn-sync")[2])

    def test_normal_restore(self):
        _, cfg, write, last = run(cfg=dict(MANUAL, iccid=B, profile_restore=SAVED), payload=AUTO)
        self.assertEqual(write, "carrier.example\n")
        self.assertNotIn("profile_restore", cfg)
        self.assertEqual(last["pending_reattach_iccid"], B)

    def test_refuse_unsafe_reset(self):
        for case in ["timeout", "protected", "swap", "reserved"]:
            with self.subTest(case=case):
                reply, cfg, write, _ = run(case)
                self.assertFalse(reply["ok"])
                self.assertIsNone(write)
                self.assertEqual(cfg, LEGACY)

    def test_idempotent(self):
        reply, cfg, write, _ = run("blank")
        self.assertEqual(reply["apply"], "unchanged")
        self.assertIsNone(write)
        self.assertEqual(cfg, LEGACY)

    def test_new_manual_saves_empty_baseline(self):
        reply, cfg, write, _ = run("blank", payload=MANUAL)
        self.assertEqual(write, "private.example\n")
        self.assertEqual(cfg["profile_restore"]["apn"], "")
        self.assertEqual(cfg["profile_restore"]["token"], B)

    def test_secondary_session_only(self):
        self.assertIsNone(run("internal")[2])

    def test_failed_reset(self):
        reply, cfg, _, _ = run("failed")
        self.assertFalse(reply["ok"])
        self.assertEqual(cfg, LEGACY)

    def test_failed_sync_keeps_restore(self):
        saved_auto = dict(AUTO, iccid=B, profile_restore=SAVED)
        reply, cfg, _, _ = run("failed", cfg=saved_auto, cmd="apn-sync")
        self.assertFalse(reply["ok"])
        self.assertEqual(cfg, saved_auto)

    def test_missing_readback_keeps_restore(self):
        saved = dict(MANUAL, iccid=B, profile_restore=SAVED)
        reply, cfg, write, _ = run("timeout", cfg=saved, payload=AUTO)
        self.assertFalse(reply["ok"])
        self.assertIsNone(write)
        self.assertEqual(cfg, saved)


if __name__ == "__main__":
    unittest.main()
