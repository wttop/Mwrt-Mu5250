#!/usr/bin/env python3
"""Regression tests for Mainline 7.3.9 5G Ethernet PDU L2 transparent bridge (5G LAN / TSN)."""
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BRIDGE_SH = ROOT / "rootfs-overlay/usr/libexec/u60-eth-bridge.sh"
DAEMON_SH = ROOT / "rootfs-overlay/usr/libexec/u60-5g-daemon.sh"
INIT_5G = ROOT / "rootfs-overlay/etc/init.d/u60-5g"
IPA_ACCEL_SH = ROOT / "rootfs-overlay/usr/sbin/u60-ipa-accel"
HOTPLUG_USB = ROOT / "rootfs-overlay/etc/hotplug.d/net/20-u60-usb-lan"
U60_CTL = ROOT / "rootfs-overlay/usr/bin/u60-ctl"
LOCKS_JS = ROOT / "rootfs-overlay/www/luci-static/resources/view/u60/locks.js"
IPA_CTL_C = ROOT / "src/u60-ipa-ctl.c"
IPA_DATA_C = ROOT / "kernel-7.3.9/ipa_data-v6.0.c"
CORE_PATCH = ROOT / "kernel-7.3.9/patches/linux-7.3.9-u60pro-core.patch"


def write_exe(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8", newline="\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class EthBridgeLifecycleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.td = tempfile.TemporaryDirectory()
        self.base = Path(self.td.name)
        self.bin_dir = self.base / "bin"
        self.state_dir = self.base / "state"
        self.run_dir = self.base / "run"
        self.sys_net = self.base / "sys_net"
        self.proc_br = self.base / "proc_br"
        self.init_dir = self.base / "init.d"
        self.uci_db = self.base / "uci.json"
        self.cmd_log = self.base / "cmd.log"

        for d in (
            self.bin_dir,
            self.state_dir,
            self.run_dir,
            self.sys_net / "br-lan/bridge",
            self.sys_net / "rmnet_eth0",
            self.proc_br,
            self.init_dir,
        ):
            d.mkdir(parents=True, exist_ok=True)

        (self.sys_net / "br-lan/bridge/group_fwd_mask").write_text("0\n", encoding="utf-8")
        for nf in ("bridge-nf-call-iptables", "bridge-nf-call-ip6tables", "bridge-nf-call-arptables"):
            (self.proc_br / nf).write_text("1\n", encoding="utf-8")

        self.uci_db.write_text(
            json.dumps(
                {
                    "dhcp.lan.dhcpv4": "server",
                    "dhcp.lan.dhcpv6": "server",
                    "dhcp.lan.ra": "server",
                    "firewall.@defaults[0].flow_offloading": "1",
                    "firewall.@defaults[0].flow_offloading_hw": "1",
                }
            ),
            encoding="utf-8",
        )

        # Mock jsonfilter
        write_exe(
            self.bin_dir / "jsonfilter",
            """#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
fpath, expr = None, None
i = 0
while i < len(args):
    if args[i] == '-i' and i + 1 < len(args):
        fpath = args[i + 1]; i += 2
    elif args[i] == '-e' and i + 1 < len(args):
        expr = args[i + 1]; i += 2
    else:
        i += 1
data = json.loads(open(fpath, encoding='utf-8').read())
key = expr.replace('@.', '')
val = data.get(key)
if val is not None:
    print(val)
else:
    sys.exit(1)
""",
        )

        # Mock uci
        write_exe(
            self.bin_dir / "uci",
            f"""#!/usr/bin/env python3
import json, sys
db_path = {str(self.uci_db)!r}
log_path = {str(self.cmd_log)!r}
args = [a for a in sys.argv[1:] if a != '-q']
with open(log_path, 'a', encoding='utf-8') as lf:
    lf.write('uci ' + ' '.join(args) + '\\n')
db = json.loads(open(db_path, encoding='utf-8').read())
if not args:
    sys.exit(1)
cmd = args[0]
if cmd == 'get':
    k = args[1]
    if k in db:
        print(db[k])
    else:
        sys.exit(1)
elif cmd == 'set':
    k, v = args[1].split('=', 1)
    v = v.strip("'\\"")
    db[k] = v
    open(db_path, 'w', encoding='utf-8').write(json.dumps(db))
elif cmd == 'delete':
    db.pop(args[1], None)
    open(db_path, 'w', encoding='utf-8').write(json.dumps(db))
elif cmd == 'commit':
    pass
""",
        )

        # Mock ip, sysctl, logger, nft, fw4
        for tool in ("ip", "sysctl", "logger", "nft", "fw4"):
            write_exe(
                self.bin_dir / tool,
                f"""#!/bin/sh
printf '%s %s\\n' "{tool}" "$*" >> "{self.cmd_log}"
exit 0
""",
            )

        for svc in ("dnsmasq", "odhcpd", "u60-ipacm", "firewall"):
            write_exe(
                self.init_dir / svc,
                f"""#!/bin/sh
printf 'init:{svc} %s\\n' "$*" >> "{self.cmd_log}"
exit 0
""",
            )

    def tearDown(self) -> None:
        self.td.cleanup()

    def run_bridge(self, *args: str) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env.update(
            {
                "PATH": f"{self.bin_dir}:{env.get('PATH', '')}",
                "U60_STATE_DIR": str(self.state_dir),
                "U60_RUN_DIR": str(self.run_dir),
                "U60_SYS_NET": str(self.sys_net),
                "U60_PROC_BRIDGE_NF": str(self.proc_br),
                "U60_INIT_DIR": str(self.init_dir),
                "U60_IPA_ACCEL": str(IPA_ACCEL_SH),
                "U60_FORCE_MAINLINE_IPA": "1",
            }
        )
        return subprocess.run(
            ["/bin/sh", str(BRIDGE_SH), *args],
            env=env,
            text=True,
            capture_output=True,
        )

    def test_is_enabled_detection(self) -> None:
        self.assertNotEqual(self.run_bridge("is-enabled").returncode, 0)

        (self.state_dir / "apn-cfg.json").write_text(
            json.dumps({"pdp_type": "IPV4V6", "eth_mode": "bridge"}), encoding="utf-8"
        )
        self.assertNotEqual(self.run_bridge("is-enabled").returncode, 0)

        (self.state_dir / "apn-cfg.json").write_text(
            json.dumps({"pdp_type": "Ethernet", "eth_mode": "router"}), encoding="utf-8"
        )
        self.assertNotEqual(self.run_bridge("is-enabled").returncode, 0)

        (self.state_dir / "apn-cfg.json").write_text(
            json.dumps({"pdp_type": "Ethernet", "eth_mode": "bridge"}), encoding="utf-8"
        )
        self.assertEqual(self.run_bridge("is-enabled").returncode, 0)

    def test_enter_sync_leave_and_mainline_flowtable_pause_restore(self) -> None:
        (self.state_dir / "apn-cfg.json").write_text(
            json.dumps({"pdp_type": "Ethernet", "eth_mode": "bridge"}), encoding="utf-8"
        )
        (self.run_dir / "u60-ipa-ft.synced").write_text("", encoding="utf-8")

        # Enter L2 bridge mode
        res = self.run_bridge("enter", "1500")
        self.assertEqual(res.returncode, 0, res.stderr)

        db = json.loads(self.uci_db.read_text(encoding="utf-8"))
        self.assertEqual(db.get("dhcp.lan.ignore"), "1")
        self.assertEqual(db.get("dhcp.lan.dhcpv4"), "disabled")
        self.assertEqual(db.get("dhcp.lan.dhcpv6"), "disabled")
        self.assertEqual(db.get("dhcp.lan.ra"), "disabled")
        # Mainline L3 flowtable is paused without creating persistent ipa-accel.disabled
        self.assertEqual(db.get("firewall.@defaults[0].flow_offloading"), "0")
        self.assertEqual(db.get("firewall.@defaults[0].flow_offloading_hw"), "0")
        self.assertFalse((self.state_dir / "ipa-accel.disabled").exists())
        self.assertFalse((self.run_dir / "u60-ipa-ft.synced").exists())

        self.assertEqual((self.sys_net / "br-lan/bridge/group_fwd_mask").read_text().strip(), "0xfff8")
        for nf in ("bridge-nf-call-iptables", "bridge-nf-call-ip6tables", "bridge-nf-call-arptables"):
            self.assertEqual((self.proc_br / nf).read_text().strip(), "0")
        self.assertTrue((self.state_dir / "eth-bridge-backup.env").is_file())
        self.assertTrue((self.run_dir / "u60-eth-bridge.active").is_file())

        log_text = self.cmd_log.read_text(encoding="utf-8")
        self.assertIn("ip link set dev rmnet_eth0 master br-lan", log_text)
        self.assertIn("ip link set dev rmnet_eth0 promisc on up", log_text)
        self.assertIn("nft delete flowtable inet fw4 ft", log_text)

        # Idempotent second enter must NOT overwrite original backup with 'disabled' values
        self.assertEqual(self.run_bridge("enter", "1500").returncode, 0)
        backup_text = (self.state_dir / "eth-bridge-backup.env").read_text(encoding="utf-8")
        self.assertIn("ORIG_DHCP_V4=server", backup_text)
        self.assertIn("ORIG_DHCP_IGNORE=\n", backup_text)

        # Sync preserves enslavement and group_fwd_mask
        (self.sys_net / "br-lan/bridge/group_fwd_mask").write_text("0\n", encoding="utf-8")
        self.assertEqual(self.run_bridge("sync").returncode, 0)
        self.assertEqual((self.sys_net / "br-lan/bridge/group_fwd_mask").read_text().strip(), "0xfff8")

        # Leave restores everything cleanly (including Mainline L3 flowtable!)
        self.cmd_log.write_text("", encoding="utf-8")
        res = self.run_bridge("leave")
        self.assertEqual(res.returncode, 0, res.stderr)

        db_after = json.loads(self.uci_db.read_text(encoding="utf-8"))
        self.assertNotIn("dhcp.lan.ignore", db_after)
        self.assertEqual(db_after.get("dhcp.lan.dhcpv4"), "server")
        self.assertEqual(db_after.get("dhcp.lan.dhcpv6"), "server")
        self.assertEqual(db_after.get("dhcp.lan.ra"), "server")
        self.assertEqual(db_after.get("firewall.@defaults[0].flow_offloading"), "1")
        self.assertEqual(db_after.get("firewall.@defaults[0].flow_offloading_hw"), "1")
        self.assertEqual((self.sys_net / "br-lan/bridge/group_fwd_mask").read_text().strip(), "0")
        self.assertFalse((self.state_dir / "eth-bridge-backup.env").exists())
        self.assertFalse((self.run_dir / "u60-eth-bridge.active").exists())

        leave_log = self.cmd_log.read_text(encoding="utf-8")
        self.assertIn("ip link set dev rmnet_eth0 nomaster", leave_log)
        self.assertIn("ip link set dev rmnet_eth0 promisc off", leave_log)
        self.assertIn("init:dnsmasq restart", leave_log)
        self.assertIn("init:odhcpd restart", leave_log)

    def test_leave_respects_user_ipa_disabled_flag(self) -> None:
        (self.state_dir / "ipa-accel.disabled").write_text("1\n", encoding="utf-8")
        self.assertEqual(self.run_bridge("enter", "1500").returncode, 0)
        self.cmd_log.write_text("", encoding="utf-8")
        self.assertEqual(self.run_bridge("leave").returncode, 0)
        db_after = json.loads(self.uci_db.read_text(encoding="utf-8"))
        self.assertEqual(db_after.get("firewall.@defaults[0].flow_offloading"), "0")
        self.assertNotIn("init:u60-ipacm start", self.cmd_log.read_text(encoding="utf-8"))

    def test_mainline_kernel_and_userspace_integration(self) -> None:
        for sh_file in (BRIDGE_SH, DAEMON_SH, INIT_5G, HOTPLUG_USB, IPA_ACCEL_SH):
            cp = subprocess.run(["sh", "-n", str(sh_file)], text=True, capture_output=True)
            self.assertEqual(cp.returncode, 0, f"{sh_file}: {cp.stderr}")

        self.assertIn("u60-eth-bridge.sh sync", HOTPLUG_USB.read_text(encoding="utf-8"))
        self.assertIn("u60-eth-bridge.sh leave", U60_CTL.read_text(encoding="utf-8"))
        self.assertIn("u60-apn-eth-mode", LOCKS_JS.read_text(encoding="utf-8"))

        ipa_ctl_txt = IPA_CTL_C.read_text(encoding="utf-8")
        self.assertIn("eth_epid=6", ipa_ctl_txt)
        self.assertIn("eth_consumer_pipe=13", ipa_ctl_txt)
        self.assertIn("eth_producer_pipe=30", ipa_ctl_txt)

        ipa_data_txt = IPA_DATA_C.read_text(encoding="utf-8")
        self.assertIn("[IPA_ENDPOINT_AP_MODEM_ETH_TX]", ipa_data_txt)
        self.assertIn(".endpoint_id\t= 13,", ipa_data_txt)
        self.assertIn(".channel_id\t= 20,", ipa_data_txt)

        patch_txt = CORE_PATCH.read_text(encoding="utf-8")
        self.assertIn('.kind\t\t= "rmnet_eth"', patch_txt)
        self.assertIn('MODULE_ALIAS_RTNL_LINK("rmnet_eth");', patch_txt)
        self.assertIn("IPA_ENDPOINT_AP_MODEM_ETH_TX", patch_txt)
        self.assertIn("U60_IPA6_MODEM_EMB_PIPE13_FLT_RESET_GUARD", patch_txt)
        self.assertIn("U60_IPA6_MODEM_EMB_PIPE13_FLT_CFG_GUARD", patch_txt)
        self.assertIn("(endpoint_id == 2 || endpoint_id == 13)", patch_txt)
        self.assertIn("U60_IPA_GSI_SUBQUEUE_BQL_FIX", patch_txt)
        self.assertIn("netdev_tx_sent_queue(", patch_txt)
        self.assertIn("netdev_tx_completed_queue(", patch_txt)


if __name__ == "__main__":
    unittest.main()
