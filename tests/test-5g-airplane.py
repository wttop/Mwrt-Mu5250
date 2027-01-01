#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise DMS, reattach and WDS startup with synthetic modem and SIM state."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "rootfs-overlay/usr/libexec/u60-5g-daemon.sh"
SOURCE = SCRIPT.read_text()
DMS = SOURCE[SOURCE.index("# 1. Wait for modem QRTR"):SOURCE.index("# Ensure MPSS OTA")]
APN = SOURCE[SOURCE.index("# On live SIM hot-swap"):SOURCE.index("# Arm MPSS OTA QoS capture (0xB800")]

NAS = SOURCE[SOURCE.index("# Wait for NAS PS registration"):SOURCE.index("QMI_PID=$!")]

STUBS = r"""
set -u
event=$1
flag=airplane-mode.enabled
reattach_needed=true cid1_changed=false
SUB=1 EP_IFACE=0 MUX_ID=1 PROFILE=0 IP_FAM=4 RX_PIPE=1 TX_PIPE=2
COLD_FLAG="" APN_ARGS="" STATE_FILE=state cur_sim_iccid=synthetic-card
fake_wwan() { echo dial >> calls; }
mark() { if [ "$event" = "$1" ]; then : > "$flag"; fi; }
log() { echo "$*" >> messages; }
sleep() {
    mark delay
    if [ "$event" = last ] && [ "$nas_wait" -eq 25 ]; then : >mobile-data.disabled; fi
}
run_qmi_diag() { mark arm; }
flock() {
    n=$(wc -l < calls | tr -d ' ')
    mark "lock$n"
    [ "$event" != timeout ]
}
fake_at() {
    echo "$2" >> calls
    mark at
    [ "$event" != fallback ] && [ "$event" != at ]
}
qmicli() {
    case "$2" in
        --nas-get-serving-system)
            case "$event" in
                flight) : > "$flag" ;;
                data-off) : >mobile-data.disabled ;;
                timeout|last) return 0 ;;
            esac
            echo "Registration state: 'registered'" ;;
        --dms-get-operating-mode)
            if [ -f queried ] || [ "$event" = online ]; then echo "Mode: 'online'"
            else : > queried; echo "Mode: 'low-power'"; fi ;;
        --dms-set-operating-mode=online) echo online >> calls ;;
        *) exit 2 ;;
    esac
}
: >calls
: >messages
case "$event" in
    active) echo '{"call_state":"active"}' > u60-voice-state.json ;;
    unchanged) reattach_needed=false ;;
esac
mark before
"""


def run(block, event):
    script = (block.replace("/usr/sbin/u60-nas-ctl", "fake_at")
              .replace("/usr/sbin/u60-qmi-wwan", "fake_wwan")
              .replace("/tmp/run/", "").replace("/data/openwrt-custom/state/", "").replace("/tmp/", ""))
    assert "/usr/" not in script and "/data/" not in script and "/tmp/" not in script
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run([os.environ.get("TEST_SH", "sh"), "-c", STUBS + script + "\nwait\n", "fixture", event],
                       cwd=tmp, check=True, timeout=5)
        return (Path(tmp) / "calls").read_text().splitlines(), (Path(tmp) / "messages").read_text()


class TestAirplane(unittest.TestCase):
    def test_dms(self):
        for event, expected in [("online", []), ("before", []), ("arm", []), ("at", ["AT+CFUN=1"]),
                                ("normal", ["AT+CFUN=1"]), ("fallback", ["AT+CFUN=1", "online"])]:
            with self.subTest(event=event):
                self.assertEqual(run(DMS, event)[0], expected)

    def test_reattach(self):
        for event, expected in [("active", []), ("unchanged", []), ("before", []),
                                ("lock0", []), ("delay", ["AT+CFUN=4"]),
                                ("lock1", ["AT+CFUN=4"]), ("timeout", []),
                                ("normal", ["AT+CFUN=4", "AT+CFUN=1"])]:
            with self.subTest(event=event):
                self.assertEqual(run(APN, event)[0], expected)

    def test_registration(self):
        for event, expected in [("before", []), ("flight", []), ("data-off", []), ("last", []),
                                ("normal", ["dial"]), ("timeout", ["dial"])]:
            with self.subTest(event=event):
                self.assertEqual(run(NAS, event)[0], expected)

    def test_session_log(self):
        self.assertNotIn("synthetic-card", run(NAS, "normal")[1])

    def test_low_power_does_not_identify_a_cold_boot(self):
        messages = run(DMS, "normal")[1]
        self.assertIn("low-power", messages)
        self.assertNotIn("cold-booted", messages)


if __name__ == "__main__":
    unittest.main()
