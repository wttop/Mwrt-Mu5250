#!/usr/bin/env python3
"""
Regression test verifying WDI3 hardware flowtable anti-thrashing, P2P UDP
fan-out / per-client slot caps, QMI 0x37 DL filter sync coalescing & dedup,
MLO TX-stall DTIM3 debounce, and full-hydration RX refill wakeup gating.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
WDI3_C = (ROOT / "kernel-7.3.9" / "ipa_wdi3_u60.c").read_text(encoding="utf-8")
ATH_WDI3_C = (ROOT / "kernel-7.3.9" / "ath12k_wdi3_u60.c").read_text(encoding="utf-8")
PATCH_PATH = ROOT / "kernel-7.3.9" / "patches" / "linux-7.3.9-u60pro-core.patch"


class Wdi3AntiJitterTest(unittest.TestCase):
    def test_udp_fanout_and_per_client_slot_caps(self):
        self.assertIn("#define U60_WDI3_MAX_UDP_FANOUT_PER_SPORT\t2U", WDI3_C)
        self.assertIn("#define U60_WDI3_MAX_UDP_HW_PER_CLIENT\t\t10U", WDI3_C)
        self.assertIn("#define U60_WDI3_MIN_HW_HOLD_JIFFIES\t\t(2 * HZ)", WDI3_C)
        self.assertIn("u60_wdi3_count_udp_sport_locked(", WDI3_C)
        self.assertIn("u60_wdi3_count_client_udp_hw_locked(", WDI3_C)
        self.assertIn("g_wdi3.fanout_skipped++;", WDI3_C)
        self.assertIn("g_wdi3.client_cap_skipped++;", WDI3_C)
        self.assertIn("bi_anti_thrash: fanout_skip=%llu", WDI3_C)

    def test_qmi_0x37_coalescing_and_rule_dedup(self):
        self.assertIn("struct delayed_work qmi_dl_work;", WDI3_C)
        self.assertIn("#define U60_WDI3_QMI_DL_BATCH_MS\t\t50U", WDI3_C)
        self.assertIn("#define U60_WDI3_QMI_DL_MIN_INTERVAL_MS\t\t400U", WDI3_C)
        self.assertIn("u60_wdi3_sched_qmi_dl(bool immediate)", WDI3_C)
        self.assertIn("u60_wdi3_flush_qmi_dl_sync(void)", WDI3_C)
        self.assertIn("memcmp(rules, g_wdi3.last_qmi_dl_rules,", WDI3_C)
        self.assertIn("g_wdi3.qmi_dl_dedup_skips++;", WDI3_C)
        self.assertIn("qmi_dl_anti_jitter: coalesced=%llu dedup=%llu", WDI3_C)
        self.assertNotIn("schedule_work(&g_wdi3.qmi_dl_work)", WDI3_C)
        self.assertNotIn("flush_work(&g_wdi3.qmi_dl_work)", WDI3_C)
        self.assertNotIn("cancel_work_sync(&g_wdi3.qmi_dl_work)", WDI3_C)

    def test_wdi3_rx_full_hydration_wakeup_gate(self):
        self.assertIn("ath12k_u60_wdi3_rx_needs_hydration(struct ath12k_dp *dp)", ATH_WDI3_C)
        self.assertIn("atomic_read(&dp->u60_rx_refill_deficit) > 0", ATH_WDI3_C)
        self.assertIn("atomic_read(&dp->u60_rx_hydrated) < max_hyd", ATH_WDI3_C)
        watch_pos = ATH_WDI3_C.index("bool ath12k_u60_wdi3_should_watch_rx_rings")
        watch_slice = ATH_WDI3_C[watch_pos : watch_pos + 500]
        self.assertIn("ath12k_u60_wdi3_rx_needs_hydration(dp)", watch_slice)
        pkt_pos = ATH_WDI3_C.index("static void ath12k_u60_wdi3_on_rx_peer_pkt")
        pkt_slice = ATH_WDI3_C[pkt_pos : pkt_pos + 800]
        self.assertIn("ath12k_u60_wdi3_rx_needs_hydration(dp)", pkt_slice)

    def test_mlo_tx_stall_dtim3_debounce_in_core_patch_when_regenerated(self):
        if not PATCH_PATH.exists():
            return
        patch_txt = PATCH_PATH.read_text(encoding="utf-8")
        if "U60_ATH12K_MLO_TX_STALL_DTIM3_DEBOUNCE" in patch_txt:
            self.assertIn("380ULL * NSEC_PER_MSEC", patch_txt)
            self.assertIn("1000ULL * NSEC_PER_MSEC", patch_txt)
            self.assertIn("U60_ATH12K_WIFI7_NOTE_STA_TX_ENQ_HW80211_ONLY", patch_txt)


if __name__ == "__main__":
    unittest.main()
