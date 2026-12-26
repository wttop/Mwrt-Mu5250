#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the daemon's probe decisions with stub counters, no live traffic."""
from pathlib import Path
import subprocess
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "rootfs-overlay/usr/libexec/u60-5g-daemon.sh"
SOURCE = SCRIPT.read_text()


def function(name):
    start = SOURCE.index("\n" + name + "() {")
    return SOURCE[start:SOURCE.index("\n}", start) + 2]


def run_probe(*, rx=8, hw=10, wake_rx=8, wake_hw=10, idle=0, strikes=1, ok=0, wake_ok=False):
    # Begin after the first counter sample and replace external operations.
    start = SOURCE.index('\tpost_rx=')
    end = SOURCE.index('\t# Case 2:', start)
    body = SOURCE[start:end]
    script = r'''
set -eu
cur_rx=8
cur_tx=100
cur_hw_rx=10
v4_need=1 v6_need=0 v4_ok=$8 v6_ok=0
idle_ticks=$5 stall_strikes=$6 v6_stall_strikes=0
now_rx=$1 now_hw=$2 later_rx=$3 later_hw=$4
cat() { case "$1" in */rx_packets) echo "$now_rx";; */tx_packets) echo 100;; *) exit 2;; esac; }
read_wdi3_dl_pkts() { echo "$now_hw"; }
sleep() { now_rx=$later_rx; now_hw=$later_hw; }
wake_rc=$7
run_direct_ping() { return "$wake_rc"; }
log() { :; }
recycle_qmi_session() { echo recycle; exit 0; }
for once in 1; do
''' + body + r'''
done
echo "$stall_strikes $v6_stall_strikes"
'''
    args = (rx, hw, wake_rx, wake_hw, idle, strikes, int(not wake_ok), ok)
    return subprocess.check_output(["sh", "-c", script, "fixture", *map(str, args)], text=True).strip()


class TestWatchdog(unittest.TestCase):
    def test_probe_rx(self):
        self.assertEqual(run_probe(rx=9), "0 0")
        self.assertEqual(run_probe(hw=11), "0 0")
        self.assertEqual(run_probe(ok=1), "0 0")

    def test_idle_retry_rx(self):
        self.assertEqual(run_probe(idle=30, wake_ok=True), "0 0")
        self.assertEqual(run_probe(idle=30, wake_rx=9), "0 0")
        self.assertEqual(run_probe(idle=30, wake_hw=11), "0 0")

    def test_persistent_loss(self):
        self.assertEqual(run_probe(strikes=0), "1 0")
        self.assertEqual(run_probe(), "recycle")
        self.assertEqual(run_probe(idle=30), "recycle")

    def test_log_once(self):
        for rc, expected in ((0, ""), (1, "[u60-5g] example\n")):
            script = function("log") + '\nlogger() { echo logged; return %d; }\nlog example' % rc
            p = subprocess.run(["sh", "-c", script], capture_output=True, text=True, check=True)
            self.assertEqual(p.stdout, "logged\n")
            self.assertEqual(p.stderr, expected)


if __name__ == "__main__":
    unittest.main()
