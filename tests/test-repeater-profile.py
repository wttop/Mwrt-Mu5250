#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run repeater-set and the supplicant renderer with in-memory UCI, no radios."""
import json
from pathlib import Path
import subprocess
import tempfile

SOURCE = (Path(__file__).resolve().parents[1] / 'rootfs-overlay/usr/sbin/u60-wifi-mgr').read_text()


def section(start, end):
    a = SOURCE.index(start)
    return SOURCE[a:SOURCE.index(end, a)]


FIXTURE = r'''
let cfg = { ssid: 'A', bssid: '02:00:00:00:00:01', key: 'fixture-A', encryption: 'psk2', enabled: '1' };
let args = ['repeater-set', ARGV[0]], is_bg = true, saved = null;
let fs = { unlink: function() {}, writefile: function() {} };
const IDLE_SLEEP_FILE = 'idle', IDLE_SINCE_FILE = 'since';
function mono_uptime_sec() { return 42; }
function bump_cfg_stamp() {}
function sh_rc(s) {}
function ensure_cfg_lock(s) {}
function load_saved_nets() { return json(ARGV[1]); }
function save_net_profile(v) { saved = v; }
let uci = { cursor: function() {
    return {
        load: function() {},
        get: function(c, s, k) { if (s == 'repeater') return k ? cfg[k] : s; },
        set: function(c, s, k, v) { if (s == 'repeater') cfg[k] = v; },
        commit: function() {}
    };
} };
'''
FIXTURE += section('function safe_json(', 'function is_valid_ipv4(')
FIXTURE += section('function hex_encode_str(', 'function ensure_valid_utf8(')
FIXTURE += section('function build_wpa_conf(', 'function sync_wan_firewall(')
FIXTURE += "function schedule_apply_bg() { return { ok: true, cfg, saved, wpa: build_wpa_conf(cfg, '00') }; }\n"
block = section("} else if (cmd == 'repeater-set') {", "} else if (cmd == 'prepare') {")
FIXTURE += "if (true) {\n" + block.split('{', 1)[1] + "}\n"


def apply(payload, saved=(), *, reject=False):
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, 'case.uc').write_text(FIXTURE)
        r = subprocess.run(['ucode', 'case.uc', json.dumps(payload), json.dumps(saved)],
                           cwd=tmp, capture_output=True, text=True, timeout=5)
        if not r.stdout:
            raise RuntimeError(r.stderr)
        reply = json.loads(r.stdout)
        if reject:
            assert r.returncode == 1 and not reply['ok'] and 'key' in reply['error']
        else:
            assert r.returncode == 0 and reply['ok']
            for field in ('ssid', 'bssid', 'key'):
                assert reply['saved'][field] == reply['cfg'][field]
            if reply['cfg']['encryption'] == 'none':
                assert not reply['saved']['key']
            if payload.get('ssid') == 'B':
                assert reply['saved']['key'] != 'fixture-A'
            return reply['wpa']


if __name__ == '__main__':
    new = dict(ssid='B', enabled=True, encryption='psk2')
    profile = dict(ssid='B', key='fixture-B', encryption='psk2')
    out = apply(dict(new, key='fixture-B'))
    assert 'bssid=' not in out and 'fixture-B' in out
    out = apply(dict(new, use_saved=True), [profile])
    assert 'bssid=' not in out and 'fixture-B' in out
    out = apply(dict(new, key='fixture-B', bssid='02:00:00:00:00:AB'))
    assert 'bssid=02:00:00:00:00:ab' in out
    apply(dict(new, use_saved=True), [dict(profile, ssid='C')], reject=True)
    apply(new, reject=True)
    out = apply(dict(ssid='B', encryption='none'))
    assert 'key_mgmt=NONE' in out and 'bssid=' not in out
    out = apply(dict(ssid='B', enabled=False))
    assert 'fixture-A' not in out and 'bssid=' not in out
    out = apply(dict(ap_band='5g'))
    assert 'bssid=02:00:00:00:00:01' in out and 'fixture-A' in out
    out = apply(dict(ssid='A', bssid=''))
    assert 'bssid=' not in out and 'fixture-A' in out
    print('PASS: repeater profiles, saved keys, BSSID and supplicant rendering')
