#!/usr/bin/env python3
"""
Regression test verifying Wi-Fi 7 (WCN7851 / ath12k + mac80211 + IPA WDI3_V2)
performance, EHT 1024-subframe BlockAck, bidirectional STR/EMLSR Negotiated TTLM,
WDI3 dormant-link reclaim, and multi-core IRQ isolation invariants.
"""

import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
PATCH = (ROOT / "kernel-7.3.9" / "patches" / "linux-7.3.9-u60pro-core.patch").read_text()
WDI3_H = (ROOT / "kernel-7.3.9" / "ipa_wdi3_u60.h").read_text()
WDI3_C = (ROOT / "kernel-7.3.9" / "ipa_wdi3_u60.c").read_text()
ATH_WDI3_C = (ROOT / "kernel-7.3.9" / "ath12k_wdi3_u60.c").read_text()
WIFI_MGR = (ROOT / "rootfs-overlay" / "usr" / "sbin" / "u60-wifi-mgr").read_text()
PERF_TUNE = (ROOT / "rootfs-overlay" / "usr" / "libexec" / "u60-perf-tune.sh").read_text()


class Wifi7PerfAndMloTest(unittest.TestCase):
    def test_eht_1024_ampdu_and_ba_mode_1024(self):
        self.assertIn(
            "hw->max_tx_aggregation_subframes = IEEE80211_MAX_AMPDU_BUF_EHT;",
            PATCH,
        )
        self.assertIn("U60_MAC80211_MLO_ADDBA_REQ_EXT_IE", PATCH)
        self.assertIn("U60_MAC80211_MLO_RETRIEVE_ADDBA_EXT", PATCH)
        self.assertIn("U60_ATH12K_SKB_CB_PEER_ID", PATCH)
        self.assertIn("WMI_BA_MODE_BUFFER_SIZE_1024", PATCH)
        self.assertIn("WMI_VDEV_PARAM_BA_MODE", PATCH)

    def test_mac80211_aql_limits_for_160mhz_eht(self):
        self.assertIn("local->aql_txq_limit_low[i] = 6000;", PATCH)
        self.assertIn("local->aql_txq_limit_high[i] = 12000;", PATCH)
        self.assertIn("local->aql_threshold = 24000;", PATCH)

    def test_ap_negotiated_ttlm_action_frames(self):
        self.assertIn("WLAN_CATEGORY_PROTECTED_EHT", PATCH)
        self.assertIn("ieee80211_u60_ap_send_neg_ttlm_req", PATCH)
        self.assertIn("U60_MAC80211_AP_RX_PROTECTED_EHT_TTLM", PATCH)
        self.assertIn("ath12k_wmi_u60_send_mlo_peer_t2lm", PATCH)
        self.assertIn("WMI_MLO_PEER_TID_TO_LINK_MAP_CMDID", PATCH)
        if "U60_ATH12K_ASSOC_RESP_TTLM_VALID_LINKS_GUARD" in PATCH:
            self.assertIn("ieee80211_mle_basic_sta_prof_size_ok", PATCH)

    def test_wdi3_rx_peer_2g_reclaim_and_tx_stall_watchdog(self):
        self.assertIn("on_rx_peer_pkt", WDI3_H)
        self.assertIn("on_rx_peer_pkt", WDI3_C)
        self.assertIn("ath12k_mac_u60_notify_wdi3_rx_peer", ATH_WDI3_C)
        self.assertIn("u60_mlo_tx_wd_wk", PATCH)
        self.assertIn("mlo_reclaim_stats:", PATCH)
        self.assertIn("mlo_neg_ttlm_stats:", PATCH)
        self.assertIn("exc_rx_wmm_ac:", WDI3_C)

    def test_mlo_link_sta_rcu_safe_delayed_work_teardown(self):
        for marker in (
            "U60_ATH12K_FREE_UNASSIGN_RCU_SAFE_CANCEL",
            "U60_ATH12K_RECONFIG_STA_RCU_SAFE_FREE",
            "U60_ATH12K_ML_STA_REMOVE_DISARM_UPFRONT",
            "U60_ATH12K_NOTE_TX_ENQ_ACTIVE_RX_AND_SINGLE_ARM",
            "u60_tx_wd_armed",
            "u60_wk_disarmed",
            "u60_last_rx_act_ns",
        ):
            self.assertIn(marker, PATCH)
        fn_pos = PATCH.index("U60_ATH12K_FREE_UNASSIGN_RCU_SAFE_CANCEL")
        fn_slice = PATCH[fn_pos : fn_pos + 1800]
        unpub_pos = fn_slice.index("rcu_assign_pointer(ahsta->link[link_id], NULL);")
        rcu_pos = fn_slice.index("synchronize_rcu();")
        cancel_pos = fn_slice.index(
            "wiphy_delayed_work_cancel(ah->hw->wiphy, &arsta->u60_mlo_tx_wd_wk);"
        )
        self.assertLess(unpub_pos, rcu_pos)
        self.assertLess(rcu_pos, cancel_pos)
        self.assertNotIn("WRITE_ONCE(arsta->u60_roam_evicted, true);", fn_slice)

        rm_pos = PATCH.index("U60_ATH12K_ML_STA_REMOVE_DISARM_UPFRONT")
        rm_slice = PATCH[rm_pos : rm_pos + 700]
        self.assertIn("WRITE_ONCE(arsta->u60_wk_disarmed, true);", rm_slice)
        self.assertNotIn("WRITE_ONCE(arsta->u60_roam_evicted, true);", rm_slice)

        rcfg_pos = PATCH.index("U60_ATH12K_RECONFIG_STA_RCU_SAFE_FREE")
        rcfg_slice = PATCH[rcfg_pos : rcfg_pos + 2200]
        rcfg_rcu = rcfg_slice.index("synchronize_rcu();")
        rcfg_cancel = rcfg_slice.index("&old_arsta->u60_mlo_tx_wd_wk")
        rcfg_kfree = rcfg_slice.index("kfree(old_arsta);")
        self.assertLess(rcfg_rcu, rcfg_cancel)
        self.assertLess(rcfg_cancel, rcfg_kfree)
        self.assertNotIn("WRITE_ONCE(old_arsta->u60_roam_evicted, true);", rcfg_slice)

    def test_pcie_msi_cpu3_isolation_and_lockless_dp_tx_complete(self):
        self.assertIn("irq_set_affinity(pp->msi_irq[0], cpumask_of(3))", PATCH)
        self.assertIn("U60_ATH12K_WIFI7_DP_TX_COMPL_DELOCKED", PATCH)
        self.assertIn('[ "$IS_MAINLINE" = "1" ] && wifi_msi_mask="8"', PERF_TUNE)
        self.assertIn('[ ! -d /sys/module/wlan ] && hb_mask="0x3"', PERF_TUNE)
        self.assertIn('start_port_instance "$host" "$_p" "2"', PERF_TUNE)
        self.assertIn('net.ipv4.tcp_congestion_control=bbr', PERF_TUNE)
        self.assertIn('net.ipv4.tcp_rmem=4096 131072 6291456', PERF_TUNE)
        self.assertIn("U60_TCP_LAN_ONLINK_SPLIT", PATCH)
        self.assertIn('#define U60_LAN_ONLINK_RMEM_CAP\t\t524288', PATCH)
        self.assertIn('tcp_set_congestion_control(sk, "cubic", false, true);', PATCH)

    def test_ap_wmm_dl_edca_fairness(self):
        self.assertIn("tx_queue_data2_aifs=2", WIFI_MGR)
        self.assertIn("tx_queue_data2_cwmin=7", WIFI_MGR)
        self.assertIn("tx_queue_data2_cwmax=15", WIFI_MGR)
        self.assertIn("tx_queue_data2_burst=3.0", WIFI_MGR)
        self.assertIn("wmm_ac_be_txop_limit=47", WIFI_MGR)
        self.assertIn("wmm_ac_vi_txop_limit=47", WIFI_MGR)

    def test_reo_quarantine_flap_storm_and_post_ssr_ap_sta_rekey(self):
        self.assertIn("#define U60_REO_QUAR_HOLD_MS\t\t30000", PATCH)
        self.assertIn("#define U60_REO_QUAR_MAX_ENTRIES\t4096", PATCH)
        self.assertIn("U60_REO_QUAR_NO_PREMATURE_INFLIGHT_UNMAP", PATCH)
        self.assertIn("if (del_inflight || time_before(jiffies, q->free_after))", PATCH)
        self.assertIn("U60_ML_PEER_DEL_PHASE0_REO_PARTNER_FIRST", PATCH)
        self.assertIn("partner_links = links & ~BIT(prim_lid);", PATCH)
        self.assertIn("U60_DP_MARK_TID_INACTIVE_BY_QADDR", PATCH)
        self.assertIn("U60_RECONFIG_SSR_GEN_NOTIFY", PATCH)
        self.assertIn("module_param_named(u60_ssr_gen, ath12k_u60_ssr_gen, uint, 0444);", PATCH)
        self.assertNotIn("ieee80211_report_low_ack(sta, 64);", PATCH)


if __name__ == "__main__":
    unittest.main()
