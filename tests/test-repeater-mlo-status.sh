#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Run the actual status parser with a synthetic STA and no hardware I/O.
set -eu
mgr="${1:-rootfs-overlay/usr/sbin/u60-wifi-mgr}"
{
	sed -n '/^const STA_RATE_TTL_SEC /p' "$mgr"
	cat <<'UC'
const REP_STATE = 'state';
let present = true, route = true, calls = 0;
let fs = { access: () => present, readfile: () => '' };
let cfg = { repeater: { enabled: true, ssid: 'example' } };
let cache = {};
let id = '02:00:00:00:00:11', mhz = 0, link_freq = 5180;
let state = 'COMPLETED';
function safe_json() { return { active: true, ip: '192.0.2.1' }; }
function resolve_wpa_cli() { return 'wpa_cli'; }
function decode_iw_ssid(v) { return v; }
function has_iface_default_route() { return route; }
function freq_to_chan(f) { return f == 5180 ? 36 : 0; }
function load_saved_nets() { return []; }
function sh(cmd) {
	if (cmd == 'iw dev wlan0 link') {
		calls++;
		return `Connected to ${id}\n\tfreq: ${link_freq}\n\tsignal: -43 dBm\n\trx bitrate: 180.0 MBit/s\n`;
	}
	assert(index(cmd, 'wpa_cli ') == 0);
	return `wpa_state=${state}\nbssid=${id}\nfreq=${mhz}\n`;
}
UC
	sed -n '/^function get_repeater_live(/,/^}$/p' "$mgr"
	cat <<'UC'
function read_at(now, ui, force) {
	return get_repeater_live(cfg, ui, force, cache, now);
}
let s = read_at(100);
assert(calls == 1 && s.freq_mhz == 5180 && s.internet_ready);
route = false;
s = read_at(116);
assert(calls == 1 && s.freq_mhz == 5180 && s.band == '5G' && s.signal_dbm == -43);
assert(s.connected && !s.internet_ready && s.error == 'no_default_route');
route = true;
assert(read_at(129, true).internet_ready && calls == 1);
read_at(130);
assert(calls == 2);
read_at(131, false, true);
assert(calls == 3);
id = '02:00:00:00:00:22';
link_freq = 2412;
assert(read_at(132).band == '2.4G' && calls == 4);
read_at(120);
assert(calls == 5);
mhz = 5180;
link_freq = 5180;
assert(read_at(133).freq_mhz == 5180 && calls == 6);
read_at(135, true);
assert(calls == 6);
state = 'DISCONNECTED';
assert(!read_at(136).connected && !cache.repeater);
state = 'COMPLETED';
assert(read_at(137).connected && calls == 7);
present = false;
assert(!read_at(138).connected && !cache.repeater);
print("repeater status: ok\n");
UC
} | ucode -
