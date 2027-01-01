#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""
Regression test for Issue #71:
1. u60-wifi-sta.sh restores wlan0 factory MAC before bringing STA up (clears
   MLO 02:52:50:00:00:fe placeholder MAC on live MLO -> WISP repeater switch).
2. u60-wifi-mgr enables WCN7851 5G+6G HBS high-band avoidance (ch >= 149, EHT160)
   when repeater is active with ap_band == '6g'.
3. repeater-toggle avoids silently switching active 2.4G/5G hotspots onto a
   previously disabled 6 GHz-only SSID, and idle-sleep does not shut down the
   local AP while WISP repeater mode is active.
4. repeater.js labels concurrent 6 GHz max width (160 MHz) and warns about
   standalone 6 GHz RNR / client visibility constraints.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
STA_SH = (ROOT / "rootfs-overlay/usr/libexec/u60-wifi-sta.sh").read_text(encoding="utf-8")
WIFI_MGR = (ROOT / "rootfs-overlay/usr/sbin/u60-wifi-mgr").read_text(encoding="utf-8")
MODEMD = (ROOT / "rootfs-overlay/usr/sbin/u60-modemd").read_text(encoding="utf-8")
REP_JS = (ROOT / "rootfs-overlay/www/luci-static/resources/view/u60/repeater.js").read_text(encoding="utf-8")


class Repeater6gAndMacTest(unittest.TestCase):
    def test_sta_restores_wlan0_factory_mac_before_up(self):
        down_pos = STA_SH.index('ip link set dev "$IFACE" down')
        addr_pos = STA_SH.index('ip link set dev "$IFACE" address "$_m2"')
        up_pos = STA_SH.index('ip link set dev "$IFACE" up')
        self.assertLess(down_pos, addr_pos)
        self.assertLess(addr_pos, up_pos)
        self.assertIn("config wifi-iface 'main_2g'", STA_SH)

    def test_repeater_6g_enables_hbs_high_band_avoidance(self):
        self.assertIn(
            "let hbs_5g_6g  = !!((slot0 == '5g' && slot2 == '6g') || "
            "(slot0 == '6g' && slot2 == '5g') || (rep_on && slot2 == '6g'));",
            WIFI_MGR,
        )

    def test_repeater_toggle_fallback_and_idle_sleep_guard(self):
        self.assertIn(
            "if (!was_en && apb == '6g' && r6_en != '1' && (r5_en == '1' || r2_en == '1'))",
            WIFI_MGR,
        )
        self.assertIn("!st.idle_sleeping && !rep_live", WIFI_MGR)
        self.assertIn("wifi_idle_off_min <= 0 || wj.repeater?.enabled", MODEMD)

    def test_repeater_webui_6g_160mhz_label_and_warning(self):
        self.assertNotIn("6 GHz 频段 (320 MHz)", REP_JS)
        self.assertIn("6 GHz 频段 (并发最高 160 MHz · 仅限 6G 终端)", REP_JS)
        self.assertIn("u60-rep-6g-warn", REP_JS)
        self.assertIn("缺少 2.4G/5G RNR 带外引导", REP_JS)


if __name__ == "__main__":
    unittest.main()
