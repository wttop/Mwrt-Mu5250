#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""
Packages the distributable U60 Pro (MU5250) Mwrt 7.3.9 Dual-Slot Stock-OS Installer:
  - release/mwrt-u60pro-7.3.9-installer.tar.gz
  - release/mwrt-u60pro-7.3.9-installer.tar.gz.sha256
  - release/u60-install.sh
"""
import argparse
import fnmatch
import gzip
import hashlib
import io
import os
import pathlib
import stat
import struct
import subprocess
import tarfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
OVERLAY_DIR = ROOT / "rootfs-overlay"
BOOT_DUAL_DIR = ROOT / "boot-dual-slot"
BIN_DIR = ROOT / "bin"
KERNEL_DIR = ROOT / "kernel-7.3.9"

CUSTOM_BIN_MAP = {
    "usr/sbin/u60-qmi-wwan": BIN_DIR / "u60-qmi-wwan",
    "usr/sbin/u60-ipa-ctl": BIN_DIR / "u60-ipa-ctl",
    "usr/sbin/u60-nas-ctl": BIN_DIR / "u60-nas-ctl",
    "usr/sbin/u60-sim": BIN_DIR / "u60-sim",
    "usr/libexec/u60-lpac": BIN_DIR / "u60-lpac",
    "usr/sbin/u60-screen-ui": BIN_DIR / "u60-screen-ui",
    "usr/sbin/u60-bootsplash": BIN_DIR / "u60-bootsplash",
    "usr/libexec/u60-qmi-diag": BIN_DIR / "u60-qmi-diag",
    "usr/libexec/u60-voiced": BIN_DIR / "u60-voiced",
    "usr/libexec/u60-smtp-send": BIN_DIR / "u60-smtp-send",
    "usr/bin/unshare": BIN_DIR / "unshare",
    "usr/bin/nsmount": BIN_DIR / "u60-nsmount",
}

OPTIONAL_BIN_MAP = {
    "sbin/procd": BIN_DIR / "procd",
    "usr/bin/dropbearconvert": BIN_DIR / "dropbearconvert",
    "usr/libexec/luci-speedtest/better-speedtest": BIN_DIR / "better-speedtest",
}


def verify_aarch64_elf_bytes(label: str, data: bytes) -> None:
    hdr = data[:20]
    if len(hdr) < 20 or hdr[:6] != b"\x7fELF\x02\x01":
        raise ValueError(
            f"{label} is not a 64-bit little-endian ELF executable/shared object (head={hdr[:8].hex(' ')})"
        )
    e_type, e_machine = struct.unpack_from("<HH", hdr, 16)
    if e_machine != 183 or e_type not in (2, 3):
        raise ValueError(
            f"{label} has unexpected ELF type={e_type} machine={e_machine} (expected ET_EXEC/ET_DYN aarch64=183)"
        )


def add_bytes(tf: tarfile.TarFile, name: str, data: bytes, mode: int = 0o755) -> None:
    ti = tarfile.TarInfo(name=name)
    ti.size = len(data)
    ti.mode = mode
    ti.uid = 0
    ti.gid = 0
    ti.uname = "root"
    ti.gname = "root"
    ti.mtime = 1766000000
    tf.addfile(ti, io.BytesIO(data))


def add_dir(tf: tarfile.TarFile, name: str, mode: int = 0o755) -> None:
    ti = tarfile.TarInfo(name=name.rstrip("/"))
    ti.type = tarfile.DIRTYPE
    ti.mode = mode
    ti.uid = 0
    ti.gid = 0
    ti.uname = "root"
    ti.gname = "root"
    ti.mtime = 1766000000
    tf.addfile(ti)


def read_boot_script(name: str) -> bytes:
    path = BOOT_DUAL_DIR / name
    data = path.read_bytes()
    if not data.startswith(b"#!/bin/sh\n") or b"\r" in data:
        raise ValueError(f"{path}: expected #!/bin/sh and LF only (no CRLF or BOM)")
    subprocess.run(["sh", "-n"], input=data, check=True)
    return data


def check_runtime_inputs(base_rootfs, overlay_rels, sig_zip):
    """Reject incomplete images before truncating the previous installer."""
    backend = "usr/libexec/luci-speedtest/better-speedtest"
    need_backend = "usr/libexec/luci-speedtest/runner" in overlay_rels
    if need_backend and backend in OPTIONAL_BIN_MAP and OPTIONAL_BIN_MAP[backend].is_file():
        binary = OPTIONAL_BIN_MAP[backend]
        verify_aarch64_elf_bytes(str(binary), binary.read_bytes())
        need_backend = False
    if sig_zip and not pathlib.Path(sig_zip).is_file():
        raise FileNotFoundError(f"Missing signaling runtime: {sig_zip}")
    need_logging = bool(sig_zip)
    if not (need_logging or need_backend):
        return

    with tarfile.open(base_rootfs, "r:gz") as tf:
        for member in tf:
            if not member.isfile() or not member.size:
                continue
            rel = member.name.removeprefix("./").strip("/")
            if need_backend and rel == backend and member.mode & 0o111:
                verify_aarch64_elf_bytes(rel, tf.extractfile(member).read(20))
                need_backend = False
            if need_logging and any(fnmatch.fnmatchcase(rel, "usr/lib/python3.*/logging/__init__" + ext)
                                    for ext in (".py", ".pyc")):
                need_logging = False
            if not (need_logging or need_backend):
                return
    if need_backend:
        raise FileNotFoundError("LuCI speedtest requires better-speedtest. Build with Go or supply the ARM64 binary.")
    if need_logging:
        raise FileNotFoundError("Signaling requires python3-logging. Rebuild the OpenWrt base rootfs.")


def main() -> None:
    default_base_tar = ROOT / "build" / "mwrt-base-rootfs.tar.gz"
    if not default_base_tar.is_file():
        default_base_tar = ROOT / "build" / "openwrt-25.12.7-stage5-raw-rootfs.tar.gz"
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-rootfs", default=str(default_base_tar))
    ap.add_argument("--boot-img", default=str(KERNEL_DIR / "mwrt-7.3.9-boot.img"))
    ap.add_argument("--out-dir", default=str(ROOT / "release"))
    ap.add_argument("--base-url", default="")
    ap.add_argument("--version", default="7.3.9-25.12.7")
    args = ap.parse_args()

    # Validate the exact bytes before opening an existing release for writing.
    bootctl = read_boot_script("u60-bootctl")
    uninstall_sh = read_boot_script("u60-uninstall")
    decide = read_boot_script("decide-boot.sh")
    wrapper = read_boot_script("rc.common.wrapper")
    inst_tpl = read_boot_script("u60-install.sh.in").decode("utf-8")

    out_dir = pathlib.Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    pkg_name = "mwrt-u60pro-7.3.9-installer.tar.gz"
    pkg_path = out_dir / pkg_name

    # Collect overlay paths so base rootfs entries superseded by overlay are skipped cleanly
    overlay_rels = {}
    for r, dnames, fnames in os.walk(OVERLAY_DIR, followlinks=False):
        # Local Python regression runs can populate the source overlay.
        # Leave target bytecode from the OpenWrt base rootfs alone.
        dnames[:] = [d for d in dnames if d != "__pycache__"]
        rp = pathlib.Path(r)
        for nm in dnames + fnames:
            sp = rp / nm
            rel = sp.relative_to(OVERLAY_DIR).as_posix()
            overlay_rels[rel] = sp

    sig_zip = os.environ.get("U60_SIGNALING_RUNTIME_ZIP", "")
    check_runtime_inputs(args.base_rootfs, overlay_rels, sig_zip)
    emitted = set()

    def ensure_parents(tf: tarfile.TarFile, arc: str) -> None:
        parts = arc.split("/")[:-1]
        cur = ""
        for p in parts:
            cur = f"{cur}/{p}" if cur else p
            if cur not in emitted:
                add_dir(tf, cur, 0o755)
                emitted.add(cur)

    with open(pkg_path, "wb") as raw_f:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw_f, compresslevel=9, mtime=1766000000) as gz_f:
            with tarfile.open(mode="w", fileobj=gz_f, format=tarfile.PAX_FORMAT) as tf:
                for d in ("rootfs", "bin", "boot"):
                    add_dir(tf, d, 0o755)
                    emitted.add(d)

                # 1. Base OpenWrt 25.12.7 rootfs
                with tarfile.open(args.base_rootfs, "r:gz") as btf:
                    for m in btf:
                        rel = m.name.removeprefix("./").strip("/")
                        if not rel:
                            continue
                        if rel in overlay_rels or rel in CUSTOM_BIN_MAP or (rel in OPTIONAL_BIN_MAP and OPTIONAL_BIN_MAP[rel].is_file()):
                            continue
                        arc = f"rootfs/{rel}"
                        if arc in emitted:
                            continue
                        ensure_parents(tf, arc)
                        ti = tarfile.TarInfo(name=arc)
                        ti.uid = 0
                        ti.gid = 0
                        ti.uname = "root"
                        ti.gname = "root"
                        ti.mtime = 1766000000
                        if m.isdir():
                            ti.type = tarfile.DIRTYPE
                            ti.mode = 0o755
                            tf.addfile(ti)
                        elif m.issym():
                            ti.type = tarfile.SYMTYPE
                            ti.linkname = m.linkname
                            ti.mode = 0o777
                            tf.addfile(ti)
                        elif m.isfile():
                            data = btf.extractfile(m).read()
                            if rel == "www/luci-static/argon/css/cascade.css":
                                data = b"\n".join(ln for ln in data.splitlines() if b"services-" not in ln) + b"\n"
                            ti.size = len(data)
                            ti.mode = (m.mode & 0o777) & ~0o022
                            tf.addfile(ti, io.BytesIO(data))
                        else:
                            continue
                        emitted.add(arc)

                # 2. Unified Mwrt 7.3.9 rootfs-overlay
                for rel in sorted(overlay_rels):
                    sp = overlay_rels[rel]
                    arc = f"rootfs/{rel}"
                    if arc in emitted:
                        continue
                    ensure_parents(tf, arc)
                    if sp.is_symlink():
                        ti = tarfile.TarInfo(name=arc)
                        ti.type = tarfile.SYMTYPE
                        ti.linkname = os.readlink(sp)
                        ti.mode = 0o777
                        ti.mtime = 1766000000
                        tf.addfile(ti)
                    elif sp.is_dir():
                        add_dir(tf, arc, 0o755)
                    elif sp.is_file():
                        st_mode = stat.S_IMODE(sp.stat().st_mode)
                        mode = 0o755 if (st_mode & 0o111) else 0o644
                        if rel == "etc/shadow":
                            mode = 0o600
                        add_bytes(tf, arc, sp.read_bytes(), mode)
                    emitted.add(arc)

                # 3. Custom compiled ARM64 C daemons
                for rel, bp in sorted(CUSTOM_BIN_MAP.items()):
                    if not bp.is_file():
                        raise FileNotFoundError(f"Missing required binary: {bp}")
                    raw_bin = bp.read_bytes()
                    verify_aarch64_elf_bytes(str(bp), raw_bin)
                    arc = f"rootfs/{rel}"
                    ensure_parents(tf, arc)
                    add_bytes(tf, arc, raw_bin, 0o755)
                    emitted.add(arc)

                for rel, bp in sorted(OPTIONAL_BIN_MAP.items()):
                    if bp.is_file():
                        raw_bin = bp.read_bytes()
                        verify_aarch64_elf_bytes(str(bp), raw_bin)
                        arc = f"rootfs/{rel}"
                        ensure_parents(tf, arc)
                        add_bytes(tf, arc, raw_bin, 0o755)
                        emitted.add(arc)

                if sig_zip:
                    arc = "rootfs/usr/lib/u60-signaling/pycrate.zip"
                    ensure_parents(tf, arc)
                    add_bytes(tf, arc, pathlib.Path(sig_zip).read_bytes(), 0o644)
                    emitted.add(arc)

                # 4. Top-level Dual-Slot & Fastboot tools + signed Mwrt 7.3.9 boot.img
                if "rootfs/usr/sbin/u60-uninstall" not in emitted:
                    ensure_parents(tf, "rootfs/usr/sbin/u60-uninstall")
                    add_bytes(tf, "rootfs/usr/sbin/u60-uninstall", uninstall_sh, 0o755)
                    emitted.add("rootfs/usr/sbin/u60-uninstall")
                add_bytes(tf, "bin/u60-bootctl", bootctl, 0o755)
                add_bytes(tf, "bin/u60-uninstall", uninstall_sh, 0o755)
                for top_arc, top_bp in (
                    ("bin/unshare", BIN_DIR / "unshare"),
                    ("bin/u60-bootsplash", BIN_DIR / "u60-bootsplash"),
                    ("bin/libu60_stock_hook.so", BIN_DIR / "libu60_stock_hook.so"),
                    ("bin/u60-slot-a-fastboot-patch", BIN_DIR / "u60-slot-a-fastboot-patch"),
                ):
                    top_bytes = top_bp.read_bytes()
                    verify_aarch64_elf_bytes(str(top_bp), top_bytes)
                    add_bytes(tf, top_arc, top_bytes, 0o755)
                add_bytes(tf, "boot/decide-boot.sh", decide, 0o755)
                add_bytes(tf, "boot/rc.common.wrapper", wrapper, 0o755)
                add_bytes(tf, "boot/mwrt-7.3.9-boot.img", pathlib.Path(args.boot_img).read_bytes(), 0o644)

    sha = hashlib.sha256(pkg_path.read_bytes()).hexdigest()
    (out_dir / f"{pkg_name}.sha256").write_text(f"{sha}  {pkg_name}\n", encoding="utf-8")

    inst = (
        inst_tpl
        .replace("__DEFAULT_BASE_URL__", args.base_url.rstrip("/"))
        .replace("__PKG_FILENAME__", pkg_name)
        .replace("__EXPECTED_SHA256__", sha)
        .replace("__PKG_VERSION__", args.version)
    )
    inst_path = out_dir / "u60-install.sh"
    inst_path.write_bytes(inst.encode("utf-8"))
    inst_path.chmod(0o755)

    print(f"[OK] Built {pkg_path} ({pkg_path.stat().st_size / (1024*1024):.2f} MiB)")
    print(f"[OK] SHA-256: {sha}")
    print(f"[OK] Wrote {inst_path}")


if __name__ == "__main__":
    main()
