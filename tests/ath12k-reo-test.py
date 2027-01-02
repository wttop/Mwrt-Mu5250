#!/usr/bin/env python3
"""Run on a patched 7.3.9 source tree. Host shims, no DMA or hardware."""
import argparse
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("linux", type=Path)
parser.add_argument("--baseline", action="store_true",
                    help="check the behavior of the original U60 patch")
args = parser.parse_args()
root = args.linux / "drivers/net/wireless/ath/ath12k"
rx, peer, dp, hdr, wdi = [(root / x).read_text() for x in
                          ("dp_rx.c", "peer.c", "dp.c", "dp.h", "wdi3_u60.c")]


def cut(s, left, right):
    start = s.index(left)
    return s[start:s.index(right, start)]


def function(s, name):
    return cut(s, name, "\n}") + "\n}\n"


pre = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <limits.h>
typedef uint32_t u32;
typedef uint64_t u64;
#define HZ 250UL
static unsigned long jiffies;
#define time_before(a,b) ((long)((a)-(b)) < 0)
#define time_after(a,b) time_before(b,a)
#define spin_lock_bh(p) assert(++*(p) == 1)
#define spin_unlock_bh(p) assert(--*(p) == 0)
#define atomic_read(p) (*(p))
#define atomic_inc(p) (++*(p))
#define atomic_dec(p) (--*(p))
#define READ_ONCE(v) (v)
#define WRITE_ONCE(v,x) ((v)=(x))
#define PTR_ALIGN(v,a) ((void *)(((uintptr_t)(v)+(a)-1)&~((uintptr_t)(a)-1)))
#define unlikely(v) (v)
struct ath12k_dp {
    struct ath12k_u60_wdi3 *u60_wdi3;
    int u60_peer_del_inflight, u60_reo_quar_lock;
    unsigned long u60_reo_hold_until;
    u32 u60_reo_quar_cnt, u60_reo_early, u60_reo_early_held;
};
struct elem { unsigned long free_after; };
struct buf { void *vaddr; uintptr_t paddr_aligned; size_t size; };
enum { DMA_TO_DEVICE, DMA_BIDIRECTIONAL };
static int phase;
#define dma_sync_single_for_cpu(dev,addr,len,dir) do { \
    assert(phase == 0 && addr == 42 && len == 256 && dir == DMA_BIDIRECTIONAL); \
    phase = 1; } while (0)
#define dma_sync_single_for_device(dev,addr,len,dir) do { \
    assert(addr == 42 && len == 256); \
    assert(BASE ? (phase == 0 && dir == DMA_TO_DEVICE) : \
                  (phase == 1 && dir == DMA_BIDIRECTIONAL)); phase = 2; } while (0)
'''
pre += "#define BASE %d\n" % args.baseline
for s, key in [(rx, "U60_REO_QUAR_HOLD_MS"), (rx, "U60_REO_QUAR_MAX_ENTRIES"),
               (rx, "U60_RX_SPARE_LOW"),
               ((root / "hal.h").read_text(), "HAL_LINK_DESC_ALIGN")]:
    pre += cut(s, "#define " + key, "\n") + "\n"

if args.baseline:
    pre += "static void ath12k_u60_reo_delete_begin(struct ath12k_dp *dp) {\n"
    pre += cut(peer, "atomic_inc(&dp->u60_peer_del_inflight);",
               "ath12k_dp_link_peer_unassign") + "}\n"
    pre += "static void ath12k_u60_reo_delete_end(struct ath12k_dp *dp, int ret) {\n"
    pre += cut(peer, "WRITE_ONCE(dp->u60_reo_hold_until,\n", "return ret;") + "}\n"
else:
    pre += function(peer, "static void ath12k_u60_reo_delete_begin")
    pre += function(peer, "static void ath12k_u60_reo_delete_end")
    pre += function(hdr, "struct ath12k_u60_rx_pressure {").rstrip() + ";\n"
    pre += function(rx, "static void ath12k_u60_rx_pressure_record")
    pre += function(rx, "static unsigned long ath12k_u60_reo_reap_delay")
    assert "queue_delayed_work(system_wq, &dp->u60_reo_reap_work, delay)" in rx
    assert "disable_delayed_work_sync(&dp->u60_reo_reap_work)" in rx
    pre += """struct hal_srng {
        u32 ring_size, entry_size;
        struct { struct { u32 *hp_addr, *tp_addr; } src_ring; } u;
    };\n"""
    pre += function(wdi, "static u32 ath12k_u60_srng_src_sample")
    pre += """
struct ath12k_base {
    struct { struct hal_srng srng_list[1]; } hal;
};
struct ath12k_u60_wdi3 {
    struct ath12k_base *ab;
    struct { bool vaddr_unaligned; int ring_id; } rx_refill_ring;
    bool pipes_activated, hif_suspended;
};
static bool active;
static bool ipa_u60_wdi3_pipes_active(void) { return active; }
"""
    pre += function(wdi, "u32 ath12k_u60_wdi3_rx_buf2_sample")
    cleanup = function(dp, "static void ath12k_dp_cleanup(struct ath12k_base *ab)\n{")
    assert cleanup.index("ath12k_dp_rx_stop_u60") < cleanup.index("ath12k_dp_cc_cleanup")
    assert cleanup.index("ath12k_dp_rx_stop_u60") < cleanup.index("ath12k_dp_srng_common_cleanup")
    ml = peer[peer.index("int ath12k_peer_mlo_link_peers_delete("):]
    assert ml.index("ath12k_u60_reo_delete_begin") < ml.index("ath12k_dp_peer_cleanup")
    assert ml.index("ath12k_dp_peer_cleanup") < ml.index("ath12k_peer_delete_send")
    assert ml.count("ath12k_u60_reo_delete_end") == 2

body = function(rx, "static void ath12k_u60_reo_tid_defer_cleanup")
start = "memset(tid_qbuf->vaddr" if args.baseline else "dma_sync_single_for_cpu("
pre += "static void clear(struct buf *tid_qbuf) {\n"
pre += cut(body, start, "if (ab->hw_params") + "}\n"
drain = function(rx, "static void ath12k_u60_reo_quarantine_drain")
pre += """static void drain_test(struct ath12k_dp *dp, unsigned int n,
                                  bool del_inflight, bool hold_active,
                                  bool force, bool young) {
    struct elem item = {jiffies + (young ? (U60_REO_QUAR_HOLD_MS * HZ / 1000) : 0)}, *q = &item;
    (void)del_inflight;
    dp->u60_reo_quar_cnt = n;
    for (unsigned int i = 0; i < n; i++) {
"""
pre += cut(drain, "if (!force", "list_move_tail")
pre += r'''
        dp->u60_reo_quar_cnt--;
    }
}
int main(void) {
    _Alignas(128) unsigned char mem[512];
    int failures = 0;
    for (int off = 0; off < 128; ++off) {
        memset(mem, 0xa5, sizeof(mem));
        struct buf b = {mem + off, 42, 256};
        phase = 0;
        clear(&b);
        assert(phase == 2 && b.vaddr == mem + off);
        int start = off ? 128 : 0;
        for (int j = 0; j < 512; ++j) {
            if (mem[j] != ((j >= start && j < start + 256) ? 0 : 0xa5)) {
                failures++;
                break;
            }
        }
    }
    assert(failures == (BASE ? 127 : 0));
    struct ath12k_dp d = {0};
    jiffies = HZ;
    ath12k_u60_reo_delete_begin(&d);
    ath12k_u60_reo_delete_begin(&d);
    ath12k_u60_reo_delete_end(&d, -1);
    assert(d.u60_peer_del_inflight == 1 && d.u60_reo_hold_until == 31 * HZ);
    jiffies += HZ;
    ath12k_u60_reo_delete_end(&d, 0);
    assert(!d.u60_peer_del_inflight && !d.u60_reo_quar_lock);
    assert(d.u60_reo_hold_until == (BASE ? 7 : 31) * HZ);
    printf("offset mismatches=%d/128; deadline=%lu ms after failure\n",
           failures, (d.u60_reo_hold_until - HZ) * 1000 / HZ);
#if BASE
    drain_test(&d, 256, false, true, false, true);
    assert(d.u60_reo_quar_cnt == 256);
    drain_test(&d, 300, false, true, false, true);
    assert(d.u60_reo_quar_cnt == 256);
    drain_test(&d, 257, false, false, false, true);
    assert(d.u60_reo_quar_cnt == 256);
    drain_test(&d, 257, false, false, false, false);
    assert(!d.u60_reo_quar_cnt);
    drain_test(&d, 257, true, true, true, true);
    assert(!d.u60_reo_quar_cnt);
#else
    assert(U60_REO_QUAR_HOLD_MS == 30000 && U60_REO_QUAR_MAX_ENTRIES == 4096);
    /* Never prematurely unmap young (<30s) or del_inflight REO descriptors. */
    drain_test(&d, 5000, false, true, false, true);
    assert(d.u60_reo_quar_cnt == 5000 && !d.u60_reo_early && !d.u60_reo_early_held);
    drain_test(&d, 5000, true, true, false, false);
    assert(d.u60_reo_quar_cnt == 5000 && !d.u60_reo_early && !d.u60_reo_early_held);
    drain_test(&d, 4096, false, true, false, false);
    assert(d.u60_reo_quar_cnt == 4096 && !d.u60_reo_early);
    /* Aged (>=30s) entries with no in-flight delete stay bounded at 4096 during hold. */
    drain_test(&d, 4140, false, true, false, false);
    assert(d.u60_reo_quar_cnt == 4096);
    puts("5000 young/inflight entries: 0 premature unmaps; 4140 aged held entries: capped at 4096");
    drain_test(&d, 4097, false, false, false, true);
    assert(d.u60_reo_quar_cnt == 4097);
    drain_test(&d, 4097, false, false, false, false);
    assert(!d.u60_reo_quar_cnt);
    drain_test(&d, 4097, true, true, true, true);
    assert(!d.u60_reo_quar_cnt);
    assert(ath12k_u60_reo_reap_delay(100, 300, 0, false) == 200);
    assert(ath12k_u60_reo_reap_delay(100, 300, 600, false) == 500);
    assert(ath12k_u60_reo_reap_delay(300, 300, 0, true) == HZ);
    assert(ath12k_u60_reo_reap_delay(300, 300, 0, false) == 1);
    assert(ath12k_u60_reo_reap_delay(ULONG_MAX - 9, 25, 35, false) == 45);
    assert(d.u60_reo_early == 44 && d.u60_reo_early_held == 44);
    d.u60_reo_hold_until = 0;
    jiffies = ULONG_MAX - 10 * HZ;
    ath12k_u60_reo_delete_begin(&d);
    ath12k_u60_reo_delete_end(&d, -1);
    unsigned long deadline = jiffies + 30 * HZ;
    jiffies += HZ;
    ath12k_u60_reo_delete_begin(&d);
    ath12k_u60_reo_delete_end(&d, 0);
    assert(d.u60_reo_hold_until == deadline);
    jiffies = deadline + 1;
    ath12k_u60_reo_delete_begin(&d);
    ath12k_u60_reo_delete_end(&d, 0);
    assert(d.u60_reo_hold_until == jiffies + 5 * HZ);
    struct ath12k_u60_rx_pressure p = {0};
    ath12k_u60_rx_pressure_record(&p, 1770, 22);
    ath12k_u60_rx_pressure_record(&p, 1792, 0);
    ath12k_u60_rx_pressure_record(&p, 0, 1792);
    assert(p.samples == 3 && !p.buf0_min && !p.buf2_min);
    assert(p.masked_low == 1 && p.buf0_zero == 1 && p.buf2_zero == 1);
    u32 hp = 4, tp = 60;
    struct hal_srng r = {64, 4, {{&hp, &tp}}};
    bool valid = false;
    assert(ath12k_u60_srng_src_sample(&r, &valid) == 2 && valid);
    valid = false;
    hp = 64;
    assert(!ath12k_u60_srng_src_sample(&r, &valid) && !valid);
    hp = tp;
    assert(!ath12k_u60_srng_src_sample(&r, &valid) && valid);
    struct ath12k_base ab = {0};
    struct ath12k_u60_wdi3 w = {.ab = &ab, .pipes_activated = true};
    w.rx_refill_ring.vaddr_unaligned = true;
    ab.hal.srng_list[0] = r;
    d.u60_wdi3 = &w;
    assert(!ath12k_u60_wdi3_rx_buf2_sample(&d, &valid) && !valid);
    active = true;
    assert(!ath12k_u60_wdi3_rx_buf2_sample(&d, &valid) && valid);
    w.hif_suspended = true;
    hp = 4;
    assert(ath12k_u60_wdi3_rx_buf2_sample(&d, &valid) == 2 && !valid);
    puts("wrap, pressure, equal totals, invalid/empty/paused/suspended: PASS");
#endif
    return 0;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / "reo"
    subprocess.run(["cc", "-std=gnu11", "-Wall", "-Werror", "-x", "c",
                    "-", "-o", str(exe)], input=pre, text=True, check=True)
    subprocess.run([str(exe)], check=True)
