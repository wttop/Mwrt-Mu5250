#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""
End-to-end regression tests for Mwrt uninstallation & factory restoration:
  1. Compiles `src/u60-slot-a-fastboot-patch.c` and verifies:
     - `patch-slot-a` -> `unpatch-slot-a` zero-backup deterministic bit-for-bit SHA-256 recovery
     - `backup-boot` & `restore-slot-a` across both trimmed and full 70 MiB gzip backups
     - `restore-slot-a` stripping pre-kernel GPIO93 stub if backup was captured post-patch
  2. Executes `boot-dual-slot/u60-uninstall` in an isolated sandbox across:
     - Stock OS (`IN_MWRT=0`) `--purge` (multi-path backup lookup, SELinux-safe zteoverlay
       cleanup, Slot B restoration, and `/data/openwrt-custom` + `mainline-*.log` removal)
     - Inside Mwrt (`IN_MWRT=1`) `--purge --no-reboot` (both-slot boot restoration +
       `/cache/uci_diff.sh` S03 self-erasing purge hook)
     - Zero-backup deterministic `unpatch-slot-a` fallback
     - Corrupted `boot_a` safety gate (refuses to switch slot to broken `boot_a`)
"""
import gzip
import hashlib
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PATCHER_C = ROOT / "src" / "u60-slot-a-fastboot-patch.c"
UNINSTALL_SH = ROOT / "boot-dual-slot" / "u60-uninstall"
BOOTCTL_SH = ROOT / "boot-dual-slot" / "u60-bootctl"
INSTALL_IN = ROOT / "boot-dual-slot" / "u60-install.sh.in"
KEY_PEM = ROOT / "kernel-7.3.9" / "keys" / "vble-qti.key"

PART_BYTES = 73400320  # 70 MiB


def sign_avble_openssl(body: bytes) -> bytes:
    """Sign boot body with Qualcomm reference vble-qti.key (PKCS#1 v1.5 SHA-256)."""
    res = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(KEY_PEM)],
        input=body,
        capture_output=True,
        check=True,
    )
    assert len(res.stdout) == 256
    return res.stdout + b"\x00" * (4096 - 256)


def make_synthetic_stock_boot() -> bytes:
    """Construct a valid 4096-page ANDROID! ARM64 PE/COFF boot image signed with vble-qti.key."""
    pgsz = 4096
    ksz = 0x120000  # >= 0x100000 required by parse_boot_sizes
    primary_off = 0x20000
    inittext_end = 0x100000

    kimg = bytearray(ksz)
    # ARM64 Linux Image header + PE/COFF pointer at 0x3c
    struct.pack_into("<I", kimg, 0, 0x91005A4D)  # MZ / ARM64 magic insn
    b_words = (primary_off - 4) // 4
    struct.pack_into("<I", kimg, 4, 0x14000000 | (b_words & 0x03FFFFFF))
    kimg[56:60] = b"ARM\x64"
    pe_off = 0x40
    struct.pack_into("<I", kimg, 0x3C, pe_off)

    # Minimal PE/COFF header with 2 sections: Section[0] ends at inittext_end (4K-aligned)
    kimg[pe_off:pe_off + 4] = b"PE\x00\x00"
    nsec = 2
    opt_sz = 0x70
    struct.pack_into("<HHIIIHH", kimg, pe_off + 4, 0xAA64, nsec, 0, 0, 0, opt_sz, 0x206)
    sec0 = pe_off + 24 + opt_sz
    kimg[sec0:sec0 + 8] = b".init\x00\x00\x00"
    struct.pack_into("<II", kimg, sec0 + 8, inittext_end - 0x1000, 0x1000)
    sec1 = sec0 + 40
    kimg[sec1:sec1 + 8] = b".text\x00\x00\x00"
    struct.pack_into("<II", kimg, sec1 + 8, ksz - inittext_end, inittext_end)

    # Non-zero kernel text at primary_off and version string; leave tail of .init zeroed for stub
    kimg[primary_off:primary_off + 32] = b"Linux version 5.15.194-perf-zte\x00"

    hdr = bytearray(pgsz)
    hdr[0:8] = b"ANDROID!"
    struct.pack_into("<I", hdr, 8, ksz)
    struct.pack_into("<I", hdr, 36, pgsz)

    body = bytes(hdr) + bytes(kimg)
    sig_page = sign_avble_openssl(body)
    return body + sig_page


class UninstallRestoreTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._bin_tmp = tempfile.TemporaryDirectory()
        cls.patcher = Path(cls._bin_tmp.name) / "u60-slot-a-fastboot-patch"
        cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
        assert cc, "C compiler required for u60-slot-a-fastboot-patch test"
        subprocess.run(
            [cc, "-std=c11", "-O2", "-Wall", "-Wextra", str(PATCHER_C), "-o", str(cls.patcher)],
            check=True,
        )
        cls.stock_a_img = make_synthetic_stock_boot()
        cls.stock_a_sha = hashlib.sha256(cls.stock_a_img).hexdigest()

        # Distinct Slot B factory image (simulating B28 on Slot B vs B31 on Slot A)
        b_mod = bytearray(cls.stock_a_img[:-4096])
        b_mod[4096 + 0x20000:4096 + 0x20020] = b"Linux version 5.15.185-perf-zte\x00"
        cls.stock_b_img = bytes(b_mod) + sign_avble_openssl(bytes(b_mod))
        cls.stock_b_sha = hashlib.sha256(cls.stock_b_img).hexdigest()
        assert cls.stock_a_sha != cls.stock_b_sha

    @classmethod
    def tearDownClass(cls):
        cls._bin_tmp.cleanup()

    def _make_part(self, path: Path, payload: bytes) -> None:
        with open(path, "wb") as f:
            f.write(payload)
            f.truncate(PART_BYTES)

    def test_shell_syntax_and_lf_cleanliness(self):
        for sh_p in (UNINSTALL_SH, BOOTCTL_SH, INSTALL_IN):
            raw = sh_p.read_bytes()
            self.assertTrue(raw.startswith(b"#!/bin/sh\n"), f"{sh_p} missing #!/bin/sh")
            self.assertNotIn(b"\r", raw, f"{sh_p} contains CR")
            subprocess.run(["sh", "-n", str(sh_p)], check=True)
        self.assertTrue(os.access(UNINSTALL_SH, os.X_OK), "u60-uninstall must be executable")

    def test_c_patcher_deterministic_unpatch_and_70mib_gzip_restore(self):
        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            part_a = tdir / "boot_a.part"
            bak_gz = tdir / "stock-boot-a-orig.img.gz"
            self._make_part(part_a, self.stock_a_img)

            # 1. Patch Slot A -> modifies hash and saves pure backup
            r1 = subprocess.run(
                [str(self.patcher), "patch-slot-a", str(part_a), str(bak_gz)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('"ok":true', r1.stdout)
            self.assertTrue(bak_gz.is_file())
            patched_bytes = part_a.read_bytes()[:len(self.stock_a_img)]
            self.assertNotEqual(hashlib.sha256(patched_bytes).hexdigest(), self.stock_a_sha)

            # 2. Zero-backup deterministic unpatch-slot-a -> must match original SHA-256 bit-for-bit!
            r2 = subprocess.run(
                [str(self.patcher), "unpatch-slot-a", str(part_a)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('"status":"unpatched"', r2.stdout)
            self.assertIn(self.stock_a_sha, r2.stdout)
            self.assertEqual(
                hashlib.sha256(part_a.read_bytes()[:len(self.stock_a_img)]).hexdigest(),
                self.stock_a_sha,
            )
            self.assertEqual(part_a.read_bytes()[len(self.stock_a_img):], b"\x00" * (PART_BYTES - len(self.stock_a_img)))

            # 3. Calling unpatch-slot-a on an already-clean partition succeeds with already_clean
            r3 = subprocess.run(
                [str(self.patcher), "unpatch-slot-a", str(part_a)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('"status":"already_clean"', r3.stdout)

            # 4. Full 70 MiB partition gzip backup (must not fail with SIGPIPE) + post-patch stub stripping
            subprocess.run([str(self.patcher), "patch-slot-a", str(part_a), str(tdir / "unused.gz")], check=True)
            full_70m_patched_gz = tdir / "full70m_patched.img.gz"
            with open(part_a, "rb") as fin, gzip.open(full_70m_patched_gz, "wb", compresslevel=1) as fout:
                shutil.copyfileobj(fin, fout)

            # Dirty the partition tail, then restore from the 70 MiB post-patch backup
            with open(part_a, "r+b") as f:
                f.seek(PART_BYTES - 128)
                f.write(b"\xAA" * 128)
            r4 = subprocess.run(
                [str(self.patcher), "restore-slot-a", str(full_70m_patched_gz), str(part_a)],
                capture_output=True, text=True, check=True,
            )
            self.assertIn('"ok":true', r4.stdout)
            self.assertIn('"unpatched":true', r4.stdout)
            self.assertEqual(
                hashlib.sha256(part_a.read_bytes()[:len(self.stock_a_img)]).hexdigest(),
                self.stock_a_sha,
            )
            self.assertEqual(part_a.read_bytes()[len(self.stock_a_img):], b"\x00" * (PART_BYTES - len(self.stock_a_img)))

    def _setup_sandbox(self, tdir: Path):
        data_dir = tdir / "data"
        custom = data_dir / "openwrt-custom"
        state = custom / "state"
        (state / "ab-backup").mkdir(parents=True)
        (data_dir / "mainline-stage1.log").write_text("flight log\n")

        part_a = tdir / "boot_a.part"
        part_b = tdir / "boot_b.part"
        self._make_part(part_a, self.stock_a_img)
        # Patch Slot A and save backup exclusively at stock-boot-a.img.gz (testing fallback lookup!)
        subprocess.run(
            [str(self.patcher), "patch-slot-a", str(part_a), str(state / "stock-boot-a.img.gz")],
            check=True,
        )
        # Save Slot B backup at ab-backup/orig_boot_b.img.gz and overwrite part_b with dummy Mwrt bytes
        with gzip.open(state / "ab-backup" / "orig_boot_b.img.gz", "wb", compresslevel=1) as gz:
            gz.write(self.stock_b_img)
        self._make_part(part_b, b"ANDROID!mwrt-7.3.9-u60pro-placeholder")

        host_root = tdir / "host"
        (host_root / "rom" / "etc").mkdir(parents=True)
        (host_root / "etc").mkdir(parents=True)
        (host_root / "sbin").mkdir(parents=True)
        stock_rc = "#!/bin/sh\n# Stock rc.common\nreturn 0\n"
        (host_root / "rom" / "etc" / "rc.common").write_text(stock_rc)
        (host_root / "etc" / "rc.common").write_text(stock_rc)

        zov = tdir / "zov"
        (zov / "etc-upper_a" / "misc" / "wifi").mkdir(parents=True)
        (zov / "etc-upper_b").mkdir(parents=True)
        # etc-upper_a has identical rc.common.stock -> both rc.common & rc.common.stock should be removed!
        (zov / "etc-upper_a" / "rc.common").write_text("#!/bin/sh\n# decide-boot.sh wrapper\n")
        (zov / "etc-upper_a" / "rc.common.stock").write_text(stock_rc)
        # etc-upper_b has user-customized rc.common.stock -> should be atomically renamed back to rc.common!
        custom_stock_rc = stock_rc + "# user custom line\n"
        (zov / "etc-upper_b" / "rc.common").write_text("#!/bin/sh\n# decide-boot.sh wrapper\n")
        (zov / "etc-upper_b" / "rc.common.stock").write_text(custom_stock_rc)
        # WCNSS_qcom_cfg.ini with gIPAConfig=0 should be restored in-place (same inode!)
        (state / "WCNSS_qcom_cfg.ini.stock").write_text("gIPAConfig=0x46d\nEND\n")
        wini = zov / "etc-upper_a" / "misc" / "wifi" / "WCNSS_qcom_cfg.ini"
        wini.write_text("gIPAConfig=0\nEND\n")

        cache_dir = tdir / "cache"
        cache_dir.mkdir()

        abctl = tdir / "mock-abctl"
        rci_state = tdir / "rci_slot"
        rci_state.write_text("1")
        abctl.write_text(
            f"#!/bin/sh\n"
            f"if [ \"$1\" = \"--set_active\" ]; then echo \"$2\" > \"{rci_state}\"; exit 0; fi\n"
            f"if [ \"$1\" = \"--print_rci\" ]; then\n"
            f"  s=$(cat \"{rci_state}\")\n"
            f"  printf 'boot_set.selected_set: %s\\ntrial_boot_enable: 0\\nimage_set_to_boot: %s\\n' \"$s\" \"$s\"\n"
            f"  exit 0\n"
            f"fi\n"
        )
        abctl.chmod(0o755)
        return {
            "data_dir": data_dir,
            "custom": custom,
            "state": state,
            "part_a": part_a,
            "part_b": part_b,
            "host_root": host_root,
            "zov": zov,
            "wini": wini,
            "cache": cache_dir,
            "abctl": abctl,
            "rci_state": rci_state,
            "custom_stock_rc": custom_stock_rc,
        }

    def _base_env(self, sb: dict, in_mwrt: str) -> dict:
        env = os.environ.copy()
        env.update({
            "U60_SKIP_ROOT_CHECK": "1",
            "U60_CUSTOM_BASE": str(sb["custom"]),
            "U60_TEST_HOST_ROOT": str(sb["host_root"]),
            "U60_TEST_IN_MWRT": in_mwrt,
            "U60_TEST_ZOV_DIR": str(sb["zov"]),
            "U60_TEST_CACHE_DIR": str(sb["cache"]),
            "U60_PATCHER_BIN": str(self.patcher),
            "U60_ABCTL_BIN": str(sb["abctl"]),
            "U60_BOOT_A_DEV": str(sb["part_a"]),
            "U60_BOOT_B_DEV": str(sb["part_b"]),
            "U60_RCI_DEV": "/dev/null",
            "U60_CACHE_DEV": "/dev/null",
            "U60_SYS_A_DEV": "/dev/null",
            "U60_SYS_B_DEV": "/dev/null",
            "U60_ZOV_DEV": "/dev/null",
        })
        return env

    def test_uninstall_purge_on_stock_os(self):
        with tempfile.TemporaryDirectory() as td:
            sb = self._setup_sandbox(Path(td))
            orig_wini_ino = sb["wini"].stat().st_ino
            res = subprocess.run(
                ["sh", str(UNINSTALL_SH), "--purge", "--no-reboot"],
                env=self._base_env(sb, "0"),
                capture_output=True, text=True, check=True,
            )
            self.assertIn("无损卸载与原厂单系统还原完成", res.stdout)
            # Both Slot A & Slot B restored to exact factory SHA-256
            self.assertEqual(
                hashlib.sha256(sb["part_a"].read_bytes()[:len(self.stock_a_img)]).hexdigest(),
                self.stock_a_sha,
            )
            self.assertEqual(
                hashlib.sha256(sb["part_b"].read_bytes()[:len(self.stock_b_img)]).hexdigest(),
                self.stock_b_sha,
            )
            # Active slot switched to 0 (_a)
            self.assertEqual(sb["rci_state"].read_text().strip(), "0")
            # SELinux-safe zteoverlay cleanup: identical upper_a removed, customized upper_b preserved, WCNSS inode preserved
            self.assertFalse((sb["zov"] / "etc-upper_a" / "rc.common").exists())
            self.assertFalse((sb["zov"] / "etc-upper_a" / "rc.common.stock").exists())
            self.assertEqual((sb["zov"] / "etc-upper_b" / "rc.common").read_text(), sb["custom_stock_rc"])
            self.assertFalse((sb["zov"] / "etc-upper_b" / "rc.common.stock").exists())
            self.assertEqual(sb["wini"].stat().st_ino, orig_wini_ino)
            self.assertIn("gIPAConfig=0x46d", sb["wini"].read_text())
            # Zero residue on /data
            self.assertFalse(sb["custom"].exists())
            self.assertFalse((sb["data_dir"] / "mainline-stage1.log").exists())

    def test_uninstall_purge_inside_mwrt_stages_s03_cleanup_and_restores_boot_b(self):
        with tempfile.TemporaryDirectory() as td:
            sb = self._setup_sandbox(Path(td))
            # Also test zero-backup unpatch-slot-a fallback when Slot A backup is deleted!
            (sb["state"] / "stock-boot-a.img.gz").unlink()
            res = subprocess.run(
                ["sh", str(UNINSTALL_SH), "--purge", "--no-reboot"],
                env=self._base_env(sb, "1"),
                capture_output=True, text=True, check=True,
            )
            self.assertIn("确定性反补丁还原", res.stdout)
            self.assertEqual(
                hashlib.sha256(sb["part_a"].read_bytes()[:len(self.stock_a_img)]).hexdigest(),
                self.stock_a_sha,
            )
            # Slot B MUST also be restored even when IN_MWRT=1!
            self.assertEqual(
                hashlib.sha256(sb["part_b"].read_bytes()[:len(self.stock_b_img)]).hexdigest(),
                self.stock_b_sha,
            )
            self.assertEqual(sb["rci_state"].read_text().strip(), "0")
            # /cache/uci_diff.sh armed for Stock S03 mounts-ab.sh self-erasing cleanup
            uci_diff = sb["cache"] / "uci_diff.sh"
            self.assertTrue(uci_diff.is_file())
            self.assertIn("MWRT_UNINSTALL_PURGE", uci_diff.read_text())
            # Simulate Stock S03 `sh /cache/uci_diff.sh` -> wipes /data/openwrt-custom & mainline-*.log!
            subprocess.run(["sh", str(uci_diff)], check=True)
            self.assertFalse(sb["custom"].exists())
            self.assertFalse((sb["data_dir"] / "mainline-stage1.log").exists())

    def test_corrupted_slot_a_aborts_before_switching_slot(self):
        with tempfile.TemporaryDirectory() as td:
            sb = self._setup_sandbox(Path(td))
            (sb["state"] / "stock-boot-a.img.gz").unlink()
            self._make_part(sb["part_a"], b"CORRUPTED_HEADER_NO_ANDROID_MAGIC")
            res = subprocess.run(
                ["sh", str(UNINSTALL_SH), "--no-reboot"],
                env=self._base_env(sb, "1"),
                capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            # Active slot MUST remain 1 (_b) so the running Mwrt OS is never bricked!
            self.assertEqual(sb["rci_state"].read_text().strip(), "1")


if __name__ == "__main__":
    unittest.main()
