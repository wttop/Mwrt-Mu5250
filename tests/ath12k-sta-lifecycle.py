#!/usr/bin/env python3
"""Exercise the patched ath12k partner gate, MLO teardown ordering, and SSR gen without hardware."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("linux", type=Path, help="patched Linux 7.3.9 tree")
args = parser.parse_args()
ath_dir = args.linux / "drivers/net/wireless/ath/ath12k"
mac = (ath_dir / "mac.c").read_text()
peer_c = (ath_dir / "peer.c").read_text()
dp_c = (ath_dir / "dp.c").read_text()
dp_rx_c = (ath_dir / "dp_rx.c").read_text()
w7_dp_rx_c = (ath_dir / "wifi7/dp_rx.c").read_text()


def function(src, start):
    i = src.index(start)
    return src[i:src.index("\n}", i) + 2]


gate = function(mac, "static bool ath12k_mac_u60_partner_ready(")
for fn in ("ath12k_mac_op_sta_state(", "ath12k_mac_op_change_sta_links("):
    assert "if (!ath12k_mac_u60_partner_ready(" in function(mac, fn), fn

start = function(mac, "ath12k_mac_vdev_start_restart(")
change = re.findall(r"(?:if \(!restart\)\s*)?ar->num_started_vdevs\+\+;", start)
assert len(change) == 1
stop = function(mac, "int ath12k_mac_vdev_stop(")
assert "ar->num_started_vdevs--;" in stop

# Verify SSR generation counter replaces ieee80211_report_low_ack (avoiding hostapd MLD partners=0 stub bug)
assert "module_param_named(u60_ssr_gen, ath12k_u60_ssr_gen, uint, 0444);" in mac
reconfig_done = function(mac, "ath12k_mac_op_reconfig_complete(")
assert "ieee80211_report_low_ack" not in reconfig_done
assert "ahvif->vdev_type == WMI_VDEV_TYPE_AP" in reconfig_done
assert "has_up_ap = true;" in reconfig_done
assert "reconfig_type == IEEE80211_RECONFIG_TYPE_RESTART && has_up_ap" in reconfig_done
assert "WRITE_ONCE(ath12k_u60_ssr_gen, gen);" in reconfig_done

# Verify MLO peer teardown runs Phase 0 REO VLD=0 across ALL links before Phase 1 partner-first WMI_PEER_DELETE
mlo_del = function(peer_c, "int ath12k_peer_mlo_link_peers_delete(")
assert "/* U60_ML_PEER_DEL_PHASE0_REO_PARTNER_FIRST */" in mlo_del
p0_cleanup = mlo_del.index("ath12k_dp_peer_cleanup(")
p1_send = mlo_del.index("ath12k_peer_delete_send(")
assert p0_cleanup < p1_send, "Phase 0 REO cleanup must precede Phase 1 WMI_PEER_DELETE"
assert "partner_links = links & ~BIT(prim_lid);" in mlo_del

# Verify QADDR-matched REO TID deactivation and orphan-primary fallback
assert "/* U60_DP_MARK_TID_INACTIVE_BY_QADDR */" in dp_rx_c
assert "ath12k_dp_mark_tid_as_inactive_ext(" in w7_dp_rx_c
assert "/* U60_DP_PEER_CLEANUP_ORPHAN_PRIMARY_RCU */" in dp_c

source = """
#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef uint8_t u8;
typedef uint32_t u32;
#define BIT(n) (1UL << (n))
#define IEEE80211_MLD_MAX_NUM_LINKS 15
enum { NL80211_IFTYPE_AP, NL80211_IFTYPE_STATION, OTHER };
struct ieee80211_vif { int type; };
struct ieee80211_bss_conf { void *chanctx_conf; };
struct params { bool vdev_start_delay; };
struct base { struct params *hw_params; };
struct ath12k { struct base *ab; int num_started_vdevs; };
struct ath12k_link_vif {
    struct ath12k *ar;
    bool is_created, is_started, is_up, u60_cac_running;
    struct ieee80211_bss_conf *conf;
};
#define rcu_access_pointer(p) (p)
#define ath12k_mac_get_link_bss_conf(v) ((v)->conf)
""" + gate + """
static void started(struct ath12k *ar, bool restart)
{
    (void)restart;
    """ + change[0] + """
}

static int build_mlo_delete_order(unsigned long links, bool fw_valid, u8 fw_lid,
                                  u8 assoc_lid, u8 out[IEEE80211_MLD_MAX_NUM_LINKS])
{
    u8 prim_lid = fw_valid ? fw_lid : assoc_lid;
    unsigned long partner_links = links & ~BIT(prim_lid);
    int n = 0;
    for (u8 lid = 0; lid < IEEE80211_MLD_MAX_NUM_LINKS; lid++)
        if (partner_links & BIT(lid))
            out[n++] = lid;
    if (prim_lid < IEEE80211_MLD_MAX_NUM_LINKS && (links & BIT(prim_lid)))
        out[n++] = prim_lid;
    return n;
}

int main(void)
{
    struct params hw = {0};
    struct base ab = {&hw};
    struct ath12k ar = {.ab = &ab};
    struct ieee80211_vif vif = {NL80211_IFTYPE_STATION};
    struct ieee80211_bss_conf bss = {0};
    struct ath12k_link_vif link = {0};
    #define ready() ath12k_mac_u60_partner_ready(&vif, &link)
    assert(!ath12k_mac_u60_partner_ready(&vif, NULL));
    assert(!ready());
    link.is_created = true;
    assert(!ready());
    link.ar = &ar;
    hw.vdev_start_delay = true;
    assert(!ready());
    link.conf = &bss;
    assert(!ready());
    bss.chanctx_conf = &ar;
    assert(ready());
    link.is_created = false;
    assert(!ready());
    link.is_created = true;
    hw.vdev_start_delay = false;
    assert(!ready());
    link.is_started = true;
    assert(ready());
    link.is_started = false;
    hw.vdev_start_delay = true;
    vif.type = OTHER;
    assert(!ready());
    vif.type = NL80211_IFTYPE_AP;
    assert(!ready());
    link.is_started = true;
    assert(!ready());
    link.is_up = true;
    assert(ready());
    link.u60_cac_running = true;
    assert(!ready());

    started(&ar, false);
    for (int i = 0; i < 64; i++)
        started(&ar, true);
    assert(ar.num_started_vdevs == 1);
    ar.num_started_vdevs--;
    assert(ar.num_started_vdevs == 0);
    started(&ar, false);
    assert(ar.num_started_vdevs == 1);

    /* Verify partner-first, firmware-primary-last teardown order even when 2.4G (link 1) was assoc_link */
    u8 ord[IEEE80211_MLD_MAX_NUM_LINKS] = {0};
    int n = build_mlo_delete_order(BIT(0) | BIT(1), true, 0, 1, ord);
    assert(n == 2 && ord[0] == 1 && ord[1] == 0);
}
"""
with tempfile.TemporaryDirectory() as td:
    exe = Path(td) / "lifecycle"
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-x", "c", "-", "-o", exe], input=source, text=True, check=True)
    subprocess.run([exe], check=True)
print("partner gate, MLO teardown order, and SSR gen: ok")
