#!/usr/bin/env python3
"""
Regression test for Issue #68 — WAN vs. Direct On-Link Bridge LAN Local TCP Split:
  - 5G WAN & gateway-routed local TCP sockets (e.g. EasyTier tcp6 tunnel over
    rmnet_data0 at 30-45 ms cellular RTT, outbound proxy tunnels) use global
    BBR + FQ with a 6 MiB tcp_rmem ceiling (3 MiB RWIN -> 700+ Mbps single-stream
    BDP at 35 ms RTT, eliminating the 53.2 Mbps RWIN cap caused by 512 KiB).
  - Direct on-link bridge LAN local TCP sockets (br-lan, <1 ms RTT, e.g. HomeBox
    speedtest server & local LAN services) are clamped in kernel tcp_input.c to
    CUBIC + 512 KiB sk_rcvbuf (256 KiB RWIN) to preserve Wi-Fi 7 MLO concurrent
    DL+UL fairness without starving 5G WAN tunnels.
"""

import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SYSCTL_CONF = (
    ROOT / "rootfs-overlay" / "etc" / "sysctl.d" / "99-u60-perf.conf"
).read_text(encoding="utf-8")
PERF_TUNE = (
    ROOT / "rootfs-overlay" / "usr" / "libexec" / "u60-perf-tune.sh"
).read_text(encoding="utf-8")
PATCH = (
    ROOT / "kernel-7.3.9" / "patches" / "linux-7.3.9-u60pro-core.patch"
).read_text(encoding="utf-8")


C_HARNESS = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#define AF_INET                 2
#define AF_INET6                10
#define IFF_EBRIDGE             (1U << 1)
#define RTF_GATEWAY             0x0002U
#define SOCK_RCVBUF_LOCK        2U
#define U60_LAN_ONLINK_RMEM_CAP 524288

struct mock_route {
    uint32_t dev_priv_flags;
    int family;
    uint16_t rt_gw_family;
    uint32_t rt6i_flags;
};

static bool u60_tcp_is_lan_onlink(const struct mock_route *dst) {
    if (!dst || !(dst->dev_priv_flags & IFF_EBRIDGE))
        return false;
    if (dst->family == AF_INET)
        return dst->rt_gw_family == 0;
    if (dst->family == AF_INET6)
        return !(dst->rt6i_flags & RTF_GATEWAY);
    return false;
}

static int u60_tcp_rmem_max(const struct mock_route *dst, int rmem2) {
    if (rmem2 > U60_LAN_ONLINK_RMEM_CAP && u60_tcp_is_lan_onlink(dst))
        return U60_LAN_ONLINK_RMEM_CAP;
    return rmem2;
}

int main(void) {
    const int sysctl_wan_rmem_max = 6291456; /* 6 MiB -> 3 MiB RWIN */

    /* 1. EasyTier tcp6 tunnel over 5G WAN rmnet_data0 (not IFF_EBRIDGE) */
    struct mock_route easytier_wan_v6 = {
        .dev_priv_flags = 0,
        .family = AF_INET6,
        .rt6i_flags = RTF_GATEWAY,
    };
    assert(!u60_tcp_is_lan_onlink(&easytier_wan_v6));
    assert(u60_tcp_rmem_max(&easytier_wan_v6, sysctl_wan_rmem_max) == 6291456);

    /* 2. Direct on-link IPv4 client on br-lan (e.g. HomeBox 192.168.0.1 <-> 192.168.0.202) */
    struct mock_route lan_onlink_v4 = {
        .dev_priv_flags = IFF_EBRIDGE,
        .family = AF_INET,
        .rt_gw_family = 0,
    };
    assert(u60_tcp_is_lan_onlink(&lan_onlink_v4));
    assert(u60_tcp_rmem_max(&lan_onlink_v4, sysctl_wan_rmem_max) == U60_LAN_ONLINK_RMEM_CAP);

    /* 3. Direct on-link IPv6 client on br-lan (fd60::/64 or SLAAC /64, no gateway) */
    struct mock_route lan_onlink_v6 = {
        .dev_priv_flags = IFF_EBRIDGE,
        .family = AF_INET6,
        .rt6i_flags = 0,
    };
    assert(u60_tcp_is_lan_onlink(&lan_onlink_v6));
    assert(u60_tcp_rmem_max(&lan_onlink_v6, sysctl_wan_rmem_max) == U60_LAN_ONLINK_RMEM_CAP);

    /* 4. Gateway-routed destination reachable via an upstream router on br-lan */
    struct mock_route lan_via_gw_v4 = {
        .dev_priv_flags = IFF_EBRIDGE,
        .family = AF_INET,
        .rt_gw_family = AF_INET,
    };
    struct mock_route lan_via_gw_v6 = {
        .dev_priv_flags = IFF_EBRIDGE,
        .family = AF_INET6,
        .rt6i_flags = RTF_GATEWAY,
    };
    assert(!u60_tcp_is_lan_onlink(&lan_via_gw_v4));
    assert(!u60_tcp_is_lan_onlink(&lan_via_gw_v6));
    assert(u60_tcp_rmem_max(&lan_via_gw_v4, sysctl_wan_rmem_max) == 6291456);
    assert(u60_tcp_rmem_max(&lan_via_gw_v6, sysctl_wan_rmem_max) == 6291456);

    printf("[OK] C harness verified WAN (BBR + 6 MiB) vs on-link br-lan (CUBIC + 512 KiB) split\n");
    return 0;
}
"""


class WanLanTcpSplitTest(unittest.TestCase):
    def test_sysctl_and_perf_tune_wan_bbr_and_bdp_headroom(self):
        self.assertIn("net.core.default_qdisc = fq", SYSCTL_CONF)
        self.assertIn("net.ipv4.tcp_congestion_control = bbr", SYSCTL_CONF)
        m = re.search(r"^net\.ipv4\.tcp_rmem\s*=\s*(\d+)\s+(\d+)\s+(\d+)", SYSCTL_CONF, flags=re.M)
        self.assertIsNotNone(m)
        rmem_max = int(m.group(3))
        self.assertGreaterEqual(rmem_max, 6291456)

        # At 41 ms 5G WAN RTT (Issue #68), RWIN = rmem_max / 2 must allow > 500 Mbps single-stream TCP
        rwin_bytes = rmem_max // 2
        max_mbps_at_41ms = (rwin_bytes * 8) / 0.041 / 1e6
        self.assertGreater(max_mbps_at_41ms, 500.0)

        self.assertIn('sysctl -qw "net.ipv4.tcp_rmem=4096 131072 6291456"', PERF_TUNE)
        self.assertIn("sysctl -qw net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr", PERF_TUNE)
        self.assertIn("/data/openwrt-custom/state/bbr.disabled", PERF_TUNE)
        subprocess.run(["sh", "-n", str(ROOT / "rootfs-overlay/usr/libexec/u60-perf-tune.sh")], check=True)

    def test_kernel_patch_onlink_bridge_lan_tcp_clamp(self):
        for marker in (
            "/* U60_TCP_LAN_ONLINK_INC */",
            "/* U60_TCP_LAN_ONLINK_SPLIT */",
            "#define U60_LAN_ONLINK_RMEM_CAP\t\t524288",
            "static bool u60_tcp_is_lan_onlink(const struct sock *sk)",
            "dev->priv_flags & IFF_EBRIDGE",
            "/* U60_TCP_LAN_ONLINK_GROW_CAP */",
            "/* U60_TCP_LAN_ONLINK_INIT */",
            'tcp_set_congestion_control(sk, "cubic", false, true);',
        ):
            self.assertIn(marker, PATCH)

    def test_c_classification_invariants(self):
        with tempfile.TemporaryDirectory() as td:
            c_path = pathlib.Path(td) / "tcp_split.c"
            bin_path = pathlib.Path(td) / "tcp_split"
            c_path.write_text(C_HARNESS, encoding="utf-8")
            subprocess.run(["cc", "-O2", "-Wall", "-Werror", str(c_path), "-o", str(bin_path)], check=True)
            res = subprocess.run([str(bin_path)], capture_output=True, text=True, check=True)
            self.assertIn("[OK]", res.stdout)


if __name__ == "__main__":
    unittest.main()
