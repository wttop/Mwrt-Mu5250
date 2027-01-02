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
function simToken(s) {
    if (test == 'flight_before') fs.writefile('airplane-mode.enabled', '1');
    if (test == 'call_before') fs.writefile('u60-voice-state.json', '{"call_state":"incoming"}');
    return test == 'swap' ? '33333333333333333333' : '22222222222222222222';
}
function sq(s) { return s; }
function safe_json_obj(s) { return s ? json(s) : {}; }
function trigger_slow_refresh() {}
function spawn_detached(s, p) { fs.writefile('restart', 'yes'); return 0; }
function sh(s) {
    if (s == '/usr/sbin/u60-nas-ctl at AT+CGDCONT?')
        return sprintf('%J', { ok: true, response: test == 'timeout' ? '' : `+CGDCONT: 1,"IPV4V6","${apn}"\nOK` });
    if (index(s, '/usr/sbin/u60-nas-ctl at AT+CFUN=') == 0) {
        let mode = substr(s, -1);
        if (!json(fs.readfile('last')).pending_reattach_iccid) die('pending cleared before AT');
        if (test == 'ack_failed' && mode == '1') fs.mkdir('./last.tmp.fixture');
        fs.writefile('calls', (fs.readfile('calls') || '') + mode);
        if (test == 'flight_mid') fs.writefile('airplane-mode.enabled', '1');
        let result = test == 'error' + mode ? 'ERROR' : 'OK';
        return sprintf('%J', { ok: true, response: `AT+CFUN=${mode}\n${result}` });
    }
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
fixture += section("function plmnAT(", "function readPlmnSelection(")
fixture += section("function apnProfilePlan(", "function readNasMode(")
fixture += section("function decodeEfIccid(", "function simCarrierFromSlot(")
fixture += section("function normalizeApnEntry(", "function changeMode(")
handlers = section("} else if (cmd == 'apn-sync')", "} else if (cmd == 'modem-bands')")
fixture += "if (false) {\n" + handlers + "}\n"
fixture = fixture.replace("/tmp/", "./").replace("/data/openwrt-custom/state/", "./").replace("sleep(1000)", "sleep(1)")


def run(case="", cfg=LEGACY, payload=RESET, cmd="apn-set"):
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "cfg").write_text(json.dumps(cfg))
        (d / "fixture.uc").write_text(fixture)
        args = [cmd, json.dumps(payload) if cmd == "apn-set" else "", case]
        # apn-sync treats ARGV[2] as a possible previous ICCID. Case labels are not ICCIDs.
        out = subprocess.run(["ucode", "fixture.uc", *args], cwd=d, text=True, capture_output=True, timeout=5)
        if not out.stdout.strip():
            raise RuntimeError(out.stderr)
        get = lambda p: (d / p).read_text() if (d / p).exists() else None
        return json.loads(out.stdout), json.loads(get("cfg")), get("write"), json.loads(get("last") or "{}")


class TestAuto(unittest.TestCase):
    def test_reattach_pending(self):
        for case, calls in [("active", ""), ("flight", ""), ("data_off", ""), ("busy", ""),
                            ("swap", ""), ("flight_before", ""), ("call_before", ""),
                            ("flight_mid", "4"), ("error4", "41"), ("error1", "41"),
                            ("ack_failed", "41"), ("normal", "41")]:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                d = Path(tmp)
                (d / "fixture.uc").write_text(fixture)
                (d / "cfg").write_text(json.dumps(LEGACY))
                (d / "last").write_text(json.dumps(dict(iccid=B, pending_reattach_iccid=B)))

                def sync(event, option="--reattach"):
                    out = subprocess.check_output(["ucode", "fixture.uc", "apn-sync", option, event],
                                                  cwd=d, text=True, timeout=5)
                    pending = json.loads((d / "last").read_text())["pending_reattach_iccid"]
                    self.assertEqual(json.loads(out)["reattach_needed"], bool(pending))
                    return pending

                # Background sync must not send CFUN or lose a pending reattach.
                self.assertEqual(sync("normal", ""), B)
                self.assertEqual(sync("normal", "--consume-reattach"), B)
                if case == "active":
                    (d / "u60-voice-state.json").write_text(json.dumps({"call_state": "active"}))
                if case == "flight":
                    (d / "airplane-mode.enabled").touch()
                if case == "data_off":
                    (d / "mobile-data.disabled").touch()
                if case == "busy":
                    (d / "u60-at.lock").mkdir()
                self.assertEqual(sync(case), "" if case == "normal" else B)
                sent = d / "calls"
                self.assertEqual(sent.read_text() if sent.exists() else "", calls)
                for flag in ["u60-voice-state.json", "airplane-mode.enabled", "mobile-data.disabled"]:
                    (d / flag).unlink(missing_ok=True)
                if case == "busy":
                    (d / "u60-at.lock").rmdir()
                if case == "ack_failed":
                    (d / "last.tmp.fixture").rmdir()
                self.assertEqual(sync("normal"), "")
                self.assertEqual(sync("normal"), "")
                self.assertEqual(sent.read_text(), calls if case == "normal" else calls + "41")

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
