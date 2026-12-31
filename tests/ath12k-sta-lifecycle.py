#!/usr/bin/env python3
"""Exercise the patched ath12k partner gate and vdev accounting without hardware."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("linux", type=Path, help="patched Linux 7.3.9 tree")
args = parser.parse_args()
mac = (args.linux / "drivers/net/wireless/ath/ath12k/mac.c").read_text()


def function(start):
    i = mac.index(start)
    return mac[i:mac.index("\n}", i) + 2]


gate = function("static bool ath12k_mac_u60_partner_ready(")
for fn in ("ath12k_mac_op_sta_state(", "ath12k_mac_op_change_sta_links("):
    assert "if (!ath12k_mac_u60_partner_ready(" in function(fn), fn

start = function("ath12k_mac_vdev_start_restart(")
change = re.findall(r"(?:if \(!restart\)\s*)?ar->num_started_vdevs\+\+;", start)
assert len(change) == 1
stop = function("int ath12k_mac_vdev_stop(")
assert "ar->num_started_vdevs--;" in stop

source = """
#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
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
}
"""
with tempfile.TemporaryDirectory() as td:
    exe = Path(td) / "lifecycle"
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-x", "c", "-", "-o", exe], input=source, text=True, check=True)
    subprocess.run([exe], check=True)
print("partner gate and vdev restart count: ok")
