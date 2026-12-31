#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline only. Use synthetic binary headers and run just the staged hook checks."""
import importlib.util
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("pack", ROOT / "scripts/package-mwrt-installer.py")
pack = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pack)
HOOKS = ("bin/u60-bootctl", "bin/u60-uninstall", "boot/decide-boot.sh", "boot/rc.common.wrapper")


class HookTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.boot = self.root / "boot-dual-slot"
        shutil.copytree(pack.BOOT_DUAL_DIR, self.boot)
        self.release = self.root / "release"
        self.package = self.release / "mwrt-u60pro-7.3.9-installer.tar.gz"
        self.overlay = self.root / "overlay"
        self.overlay.mkdir()
        self.binary = self.root / "bin"
        self.binary.mkdir()
        for name in ("unshare", "u60-bootsplash", "libu60_stock_hook.so", "u60-slot-a-fastboot-patch"):
            (self.binary / name).write_bytes(b"\x7fELF\x02\x01" + bytes(10) + struct.pack("<HH", 2, 183))
        self.base = self.root / "base.tar.gz"
        with tarfile.open(self.base, "w:gz"):
            pass
        self.img = self.root / "fixture"
        self.img.write_bytes(b"fixture")

    def build(self, sig_zip="", optional=None):
        argv = ["pack", "--base-rootfs", str(self.base), "--boot-img", str(self.img),
                "--out-dir", str(self.release)]
        with patch.multiple(pack, BOOT_DUAL_DIR=self.boot, BIN_DIR=self.binary, OVERLAY_DIR=self.overlay,
                            CUSTOM_BIN_MAP={}, OPTIONAL_BIN_MAP=optional or {}), patch.object(sys, "argv", argv), \
                patch.dict("os.environ", {"U60_SIGNALING_RUNTIME_ZIP": sig_zip}):
            pack.main()

    def test_runtime_inputs_preserve_previous_package(self):
        self.release.mkdir()
        self.package.write_bytes(b"previous")
        runtime = self.root / "runtime.zip"
        runtime.write_bytes(b"fixture")
        with self.assertRaisesRegex(FileNotFoundError, "python3-logging"):
            self.build(str(runtime))
        self.assertEqual(self.package.read_bytes(), b"previous")
        runner = self.overlay / "usr/libexec/luci-speedtest/runner"
        runner.parent.mkdir(parents=True)
        runner.touch()
        backend = "usr/libexec/luci-speedtest/better-speedtest"
        with self.assertRaisesRegex(FileNotFoundError, "better-speedtest"):
            self.build(optional={backend: self.binary / "absent"})
        self.assertEqual(self.package.read_bytes(), b"previous")
        with tarfile.open(self.base, "w:gz") as tf:
            tf.add(runtime, "./usr/lib/python3.13/logging/__init__.pyc")
            binary = self.binary / "unshare"
            binary.chmod(0o755)
            tf.add(binary, "./" + backend)
        self.build(str(runtime), {backend: self.binary / "absent"})
        with tarfile.open(self.package) as tf:
            self.assertTrue(tf.getmember("rootfs/" + backend).mode & 0o111)
            self.assertIn("rootfs/usr/lib/u60-signaling/pycrate.zip", tf.getnames())

    def test_output(self):
        cache = self.overlay / "__pycache__"
        cache.mkdir()
        (cache / "host.pyc").write_bytes(b"host")
        self.build()
        with tarfile.open(self.package) as tf:
            for k in HOOKS:
                self.assertEqual(tf.getmember(k).mode, 0o755)
                self.assertEqual(tf.extractfile(k).read(), (self.boot / Path(k).name).read_bytes())
            self.assertFalse(any("__pycache__" in k for k in tf.getnames()))
        self.assertNotIn(b"\r", (self.release / "u60-install.sh").read_bytes())

    def test_bad_input_preserves_previous_package(self):
        self.release.mkdir()
        self.package.write_bytes(b"previous")
        for name in [Path(k).name for k in HOOKS] + ["u60-install.sh.in"]:
            p = self.boot / name
            good = p.read_bytes()
            for bad in (good.replace(b"\n", b"\r\n"), b"\xef\xbb\xbf" + good, good + b"\n# comment\r\n"):
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, "LF"):
                    p.write_bytes(bad)
                    self.build()
                self.assertEqual(self.package.read_bytes(), b"previous")
            p.write_bytes(good)

    def test_staging_before_install(self):
        text = (self.boot / "u60-install.sh.in").read_text()
        start = text.index("for _hook in ")
        end = text.index("\ndone", start) + len("\ndone")
        self.assertLess(text.index("tar -xzpf"), start)
        self.assertLess(end, text.index("for _bf in u60-bootctl"))
        check = 'set -eu\ndie() { exit 41; }\nSTAGE_DIR=$1\n' + text[start:end]
        for k in HOOKS:
            dest = self.root / k
            dest.parent.mkdir(exist_ok=True)
            shutil.copyfile(self.boot / dest.name, dest)
            dest.chmod(0o755)

        def rc():
            return subprocess.run(["sh", "-c", check, "check", str(self.root)]).returncode

        self.assertEqual(rc(), 0)
        for k in HOOKS:
            p = self.root / k
            good = p.read_bytes()
            p.write_bytes(good + b"\n# comment\r\n")
            self.assertEqual(rc(), 41)
            p.write_bytes(good)
            p.chmod(0o644)
            self.assertEqual(rc(), 41)
            p.chmod(0o755)
        (self.root / HOOKS[-1]).unlink()
        self.assertEqual(rc(), 41)


if __name__ == "__main__":
    unittest.main()
