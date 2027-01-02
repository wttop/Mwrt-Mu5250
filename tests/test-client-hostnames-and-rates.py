#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for DHCP hostname persistence, ghost-STA filtering, per-client live rates, and H5 carrier unit."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOTPLUG = ROOT / "rootfs-overlay/etc/hotplug.d/dhcp/90-u60-hostnames"
WIFI_MGR = ROOT / "rootfs-overlay/usr/sbin/u60-wifi-mgr"
MODEMD = ROOT / "rootfs-overlay/usr/sbin/u60-modemd"
U60_API = ROOT / "rootfs-overlay/www/cgi-bin/u60-api"
WIFI_JS = ROOT / "rootfs-overlay/www/luci-static/resources/view/u60/wifi.js"
ARGON_OV = ROOT / "rootfs-overlay/www/luci-static/resources/argon-overview.js"
CARBON_JS = ROOT / "rootfs-overlay/www/luci-static/carbon/carbon-dash.js"
H5_APP_JS = ROOT / "rootfs-overlay/www/u60/app.js"
IPA_WDI3 = ROOT / "kernel-7.3.9/ipa_wdi3_u60.c"


class TestClientHostnamesAndRates(unittest.TestCase):
    def test_hotplug_preserves_duplicate_hostnames_and_sourcing(self):
        script_src = HOTPLUG.read_text()
        with tempfile.TemporaryDirectory() as tmp:
            tpath = Path(tmp)
            tmp_tsv = tpath / "u60-dhcp-names.tsv"
            persist_dir = tpath / "state"
            persist_dir.mkdir()
            persist_tsv = persist_dir / "dhcp-hostnames.tsv"

            patched = (
                script_src
                .replace("/tmp/u60-dhcp-names.tsv", str(tmp_tsv))
                .replace("/data/openwrt-custom/state/dhcp-hostnames.tsv", str(persist_tsv))
                .replace('"/data/openwrt-custom/state"', f'"{persist_dir}"')
            )
            hp_file = tpath / "90-u60-hostnames"
            hp_file.write_text(patched)

            def fire(action, mac, ip, host="", supplied=""):
                cmd = f'. "{hp_file}"; echo AFTER_SOURCE_OK'
                env = {
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "ACTION": action,
                    "MACADDR": mac,
                    "IPADDR": ip,
                    "HOSTNAME": host,
                    "DNSMASQ_SUPPLIED_HOSTNAME": supplied,
                }
                res = subprocess.run(["sh", "-c", cmd], capture_output=True, text=True, env=env, check=True)
                self.assertIn("AFTER_SOURCE_OK", res.stdout)

            # Multiple clients with identical hostnames connect; dnsmasq later fires update with empty HOSTNAME
            fire("add", "02:00:5E:10:00:01", "192.168.0.201", "Phone", "Phone")
            fire("add", "02:00:5E:10:00:02", "192.168.0.202", "Phone.lan", "Phone.lan")
            fire("update", "02:00:5e:10:00:01", "192.168.0.201", "", "")
            fire("add", "02:00:5e:10:00:03", "192.168.0.203", "*", "Phone")
            fire("add", "02:00:5e:10:00:04", "192.168.0.204", "Watch", "Watch")
            fire("add", "02:00:5e:10:00:05", "192.168.0.205", "Watch", "Watch")
            fire("update", "02:00:5e:10:00:04", "192.168.0.204", "*", "")
            # Reject bare IP literals as hostnames
            fire("add", "02:00:5e:10:00:99", "192.168.0.199", "192.168.0.199", "192.168.0.199")

            rows = {}
            for line in tmp_tsv.read_text().splitlines():
                parts = line.split("\t")
                rows[parts[0]] = (parts[1], parts[2])

            self.assertEqual(rows["02:00:5e:10:00:01"], ("Phone", "192.168.0.201"))
            self.assertEqual(rows["02:00:5e:10:00:02"], ("Phone", "192.168.0.202"))
            self.assertEqual(rows["02:00:5e:10:00:03"], ("Phone", "192.168.0.203"))
            self.assertEqual(rows["02:00:5e:10:00:04"], ("Watch", "192.168.0.204"))
            self.assertEqual(rows["02:00:5e:10:00:05"], ("Watch", "192.168.0.205"))
            self.assertNotIn("02:00:5e:10:00:99", rows)
            self.assertTrue(persist_tsv.exists())

    def test_wifi_mgr_ghost_filter_ssr_kick_and_per_client_rates(self):
        wm = WIFI_MGR.read_text()
        md = MODEMD.read_text()
        api = U60_API.read_text()
        wj = WIFI_JS.read_text()
        ao = ARGON_OV.read_text()
        cb = CARBON_JS.read_text()
        h5 = H5_APP_JS.read_text()
        ipa = IPA_WDI3.read_text()

        self.assertIn("function load_client_leases_and_names(scache)", wm)
        self.assertIn("function estimate_idle_sta_mbps(meta, band, if_width_mhz)", wm)
        self.assertIn("let need_query = !!net_if_need_query[net_if];", wm)
        self.assertNotIn("min(bw,", wm)

        # Orphaned hostapd MLD partner-link stubs lacking kernel driver stats must be verified & reaped
        self.assertIn("if (!ic._has_drv_stats && !(ic.mac in pmap))", wm)
        self.assertIn("function handle_ath12k_ssr_gen_if_needed()", wm)
        self.assertIn("function enrich_clients_realtime_rates(res_obj)", wm)

        # Kernel exposes per-client HW offload + bridge SW counters via /proc/net/u60_client_stats
        self.assertIn('"u60_client_stats"', ipa)
        self.assertIn("U60_CNT_DL_SLOT_V4(", ipa)
        self.assertIn("u60_br_nf_pre_routing", ipa)
        self.assertIn("u60_br_nf_post_routing", ipa)

        # PC & H5 WebUIs render per-client live downlink & uplink speeds
        self.assertIn("(txR > 0 && rxR > 0) ? (txR + ' / ' + rxR + ' Mbps')", wj)
        self.assertIn("实时速率 (下行 / 上行)", wj)
        self.assertIn("deviceTraffic: () => fs.read('/proc/net/u60_client_stats')", ao)
        self.assertIn("view.clients.rateNodes.set(macKey", cb)
        self.assertIn("function read_client_stats_live()", api)
        self.assertIn("function updateClientRatesFromState(st)", h5)

        # H5 home carrier bandwidth uses compact 'M' unit without 'hz' overflow
        self.assertIn("const bwHtml = bwNum ? (esc(String(bwNum)) + 'M') : '-';", h5)
        self.assertNotIn("ca-bw-hz", h5)

        # Modemd must sample WDI3 debugfs counters synchronously with sw_rx_b and separate dt_hw_s
        self.assertIn("let ipa_st = poll_ipa_accel_state(wan_if, ui_active, mono_s, t_ms);", md)
        self.assertIn("let dt_hw_s = (hw_ms - prev_hw_ms) / 1000.0;", md)

    def test_ucode_runtime_if_available(self):
        if not shutil.which("ucode"):
            return
        wm = WIFI_MGR.read_text()
        a = wm.index("const DHCP_NAMES_TMP")
        b = wm.index("function resolve_hapd_cli()")
        helper_src = wm[a:b]

        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "leases").write_text(
                "1798847984 02:00:5e:10:00:01 192.168.0.201 * 01:02:00:5e:10:00:01\n"
                "1798849842 02:00:5e:10:00:02 192.168.0.202 Phone 01:02:00:5e:10:00:02\n"
            )
            uc = (
                "import * as fs from 'fs';\n"
                "let uci = { cursor: function() { return { load: function(){}, foreach: function(){} }; } };\n"
                "function sh(c) { return 'daemon.info dnsmasq-dhcp[1]: DHCPACK(br-lan) 192.168.0.201 02:00:5e:10:00:01 Phone\\n'; }\n"
                + helper_src
                    .replace("/tmp/.u60-dhcp-names.seeded", "./seeded.flag")
                    .replace("/tmp/u60-dhcp-names.tsv", "./names.tsv")
                    .replace("/data/openwrt-custom/state/dhcp-hostnames.tsv", "./persist.tsv")
                    .replace("/data/openwrt-custom/state", ".")
                    .replace("/tmp/dhcp.leases", "./leases")
                    .replace("/tmp/odhcpd.leases", "./odhcpd")
                    .replace("/etc/ethers", "./ethers")
                + "\nlet ls = load_client_leases_and_names({});\n"
                "let est = estimate_idle_sta_mbps({ flags: '[AUTH][ASSOC][HT]', ht_caps: 0xc12c, ht_mcs: 'ff000000', signal_dbm: -81, got_sig: true }, '2.4G', 40);\n"
                "print(sprintf('%J\\n', { ls, est }));\n"
            )
            (d / "run.uc").write_text(uc)
            out = subprocess.check_output(["ucode", "run.uc"], cwd=d, text=True, timeout=5)
            import json
            res = json.loads(out)
            self.assertEqual(res["ls"]["02:00:5e:10:00:01"]["hostname"], "Phone")
            self.assertEqual(res["ls"]["02:00:5e:10:00:02"]["hostname"], "Phone")
            self.assertAlmostEqual(res["est"], 21.7, places=1)


if __name__ == "__main__":
    unittest.main()
