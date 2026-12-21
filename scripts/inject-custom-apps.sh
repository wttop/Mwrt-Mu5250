#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ==============================================================================
# Inject pre-installed Honk (+ Doona WebUI) and Tailscale (+ LuCI Chinese UI)
# into OpenWrt 25.12.6 base rootfs during CI build (produces build/mwrt-base-rootfs.tar.gz)
# ==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENWRT_DIR="${OPENWRT_DIR:-$REPO_ROOT/build/work/openwrt}"
RAW_ROOTFS="${1:-$REPO_ROOT/build/openwrt-25.12.6-stage5-raw-rootfs.tar.gz}"
OUT_ROOTFS="${2:-$REPO_ROOT/build/mwrt-base-rootfs.tar.gz}"

APK_BIN="$OPENWRT_DIR/staging_dir/host/bin/apk"
if [ ! -x "$APK_BIN" ]; then
    echo "ERROR: Host apk binary not found at $APK_BIN" >&2
    exit 1
fi
if [ ! -f "$RAW_ROOTFS" ]; then
    echo "ERROR: Raw OpenWrt rootfs not found at $RAW_ROOTFS" >&2
    exit 1
fi

STAGE="$(mktemp -d "${WORK_DIR:-/tmp}/mwrt-rootfs-inject.XXXXXX")"
TMP_KMOD_APK="$(mktemp "${WORK_DIR:-/tmp}/u60-builtin-kmods.XXXXXX.apk")"
trap 'rm -rf "$STAGE" "$TMP_KMOD_APK"' EXIT

echo "==> Extracting raw OpenWrt rootfs into $STAGE ..."
tar -xzf "$RAW_ROOTFS" -C "$STAGE"

echo "==> Fetching daeuniverse signing key & configuring apk feed ..."
mkdir -p "$STAGE/etc/apk/keys" "$STAGE/etc/apk/repositories.d"
curl --fail --location --silent --show-error --retry 3 \
    --proto '=https' --proto-redir '=https' \
    -o "$STAGE/etc/apk/keys/daeuniverse.pem" \
    "https://openwrt.daeuniverse.org/public-key.pem"

cat > "$STAGE/etc/apk/repositories.d/daeuniverse.list" <<'EOF'
@daeuniverse https://openwrt.daeuniverse.org/25.12/packages/aarch64_generic/packages.adb
EOF

echo "==> Generating u60-builtin-kmods virtual apk (Linux 7.3.9 built-in features) ..."
python3 - "$TMP_KMOD_APK" <<'PYEOF'
import gzip, hashlib, io, sys, tarfile

out_path = sys.argv[1]
data_buf = io.BytesIO()
with gzip.GzipFile(filename="", mode="wb", fileobj=data_buf, mtime=0) as gz:
    with tarfile.open(mode="w", fileobj=gz, format=tarfile.USTAR_FORMAT):
        pass
data_bytes = data_buf.getvalue()
datahash = hashlib.sha256(data_bytes).hexdigest()

pkginfo = (
    "pkgname = u60-builtin-kmods\n"
    "pkgver = 7.3.9-r1\n"
    "pkgdesc = Built-in Linux 7.3.9 kernel features for U60 Pro\n"
    "arch = aarch64_generic\n"
    "size = 0\n"
    "provides = kmod-nfnetlink-queue=7.3.9\n"
    "provides = kmod-nft-queue=7.3.9\n"
    "provides = kmod-sched-bpf=7.3.9\n"
    "provides = kmod-sched-core=7.3.9\n"
    "provides = kmod-veth=7.3.9\n"
    f"datahash = {datahash}\n"
).encode("ascii")

ctrl_buf = io.BytesIO()
with gzip.GzipFile(filename="", mode="wb", fileobj=ctrl_buf, mtime=0) as gz:
    with tarfile.open(mode="w", fileobj=gz, format=tarfile.USTAR_FORMAT) as tf:
        ti = tarfile.TarInfo(name=".PKGINFO")
        ti.size = len(pkginfo)
        ti.mode = 0o644
        ti.mtime = 0
        tf.addfile(ti, io.BytesIO(pkginfo))

with open(out_path, "wb") as f:
    f.write(ctrl_buf.getvalue() + data_bytes)
PYEOF

echo "==> Installing honk + doona + tailscale + LuCI Chinese packages via host apk ..."
SUDO=""
[ "$(id -u)" = "0" ] || SUDO="sudo"
$SUDO "$APK_BIN" --root "$STAGE" --arch aarch64_generic --no-scripts update
$SUDO "$APK_BIN" --root "$STAGE" --arch aarch64_generic --no-scripts --allow-untrusted add "$TMP_KMOD_APK"
$SUDO "$APK_BIN" --root "$STAGE" --arch aarch64_generic --no-scripts add \
    vmlinux-btf-builtin@daeuniverse \
    honk@daeuniverse \
    luci-app-honk@daeuniverse \
    luci-i18n-daeuniverse-zh-cn@daeuniverse \
    tailscale \
    luci-app-tailscale-community \
    luci-i18n-tailscale-community-zh-cn
$SUDO chown -R "$(id -u):$(id -g)" "$STAGE"

echo "==> Configuring default persistent paths & boot symlinks ..."
# 1. Honk default UCI config -> persistent /data/openwrt-custom/honk-data
if [ -f "$STAGE/etc/config/honk" ]; then
    sed -i "s|option enabled .*|option enabled '1'|g" "$STAGE/etc/config/honk"
    sed -i "s|option data_dir .*|option data_dir '/data/openwrt-custom/honk-data'|g" "$STAGE/etc/config/honk"
    grep -q "option data_dir" "$STAGE/etc/config/honk" || \
        printf "\toption data_dir '/data/openwrt-custom/honk-data'\n" >> "$STAGE/etc/config/honk"
fi
if [ -f "$STAGE/etc/honk/config.dae" ]; then
    sed -i "s|data_dir:.*|data_dir: '/data/openwrt-custom/honk-data'|g" "$STAGE/etc/honk/config.dae" || true
    chmod 0600 "$STAGE/etc/honk/config.dae"
fi

# 2. Tailscale default UCI config -> persistent /data/openwrt-custom/tailscale-state
if [ -f "$STAGE/etc/config/tailscale" ]; then
    sed -i "s|option state_file .*|option state_file '/data/openwrt-custom/tailscale-state/tailscaled.state'|g" "$STAGE/etc/config/tailscale"
    grep -q "option state_file" "$STAGE/etc/config/tailscale" || \
        printf "\toption state_file '/data/openwrt-custom/tailscale-state/tailscaled.state'\n" >> "$STAGE/etc/config/tailscale"
    if grep -q "option accept_routes" "$STAGE/etc/config/tailscale"; then
        sed -i "s|option accept_routes .*|option accept_routes '0'|g" "$STAGE/etc/config/tailscale"
    else
        printf "\toption accept_routes '0'\n" >> "$STAGE/etc/config/tailscale"
    fi
fi

# 3. Boot-time persistence sync helper (restores /data/openwrt-custom/honk-data/config.dae,
#    symlinks geoip/geosite, ensures tailscale0 firewall zone & dnsmasq upstream DNS)
mkdir -p "$STAGE/etc/init.d" "$STAGE/etc/rc.d"
cat > "$STAGE/etc/init.d/u60-custom-apps" <<'INITEOF'
#!/bin/sh /etc/rc.common
START=19

start() {
	HONK_DATA="/data/openwrt-custom/honk-data"
	TS_STATE="/data/openwrt-custom/tailscale-state"
	mkdir -p "$HONK_DATA" "$TS_STATE" /etc/honk
	chmod 700 "$TS_STATE" 2>/dev/null || :

	[ -f /usr/share/v2ray/geoip.dat ] && ln -sfn /usr/share/v2ray/geoip.dat "$HONK_DATA/geoip.dat"
	[ -f /usr/share/v2ray/geosite.dat ] && ln -sfn /usr/share/v2ray/geosite.dat "$HONK_DATA/geosite.dat"

	# Restore user's persisted honk config.dae if present on eMMC
	if [ -s "$HONK_DATA/config.dae" ]; then
		cp -pf "$HONK_DATA/config.dae" /etc/honk/config.dae
		chmod 600 /etc/honk/config.dae
	fi

	# Ensure tailscale0 firewall zone exists (in-place append compatible with bind-mounted firewall)
	if [ -f /etc/config/firewall ] && ! grep -q "option name 'tailscale'" /etc/config/firewall 2>/dev/null; then
		cat >> /etc/config/firewall <<'FWEOF'

config zone 'tailscale'
	option name 'tailscale'
	list device 'tailscale0'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'ACCEPT'
	option masq '1'
	option mtu_fix '1'

config forwarding 'ts_lan'
	option src 'tailscale'
	option dest 'lan'

config forwarding 'lan_ts'
	option src 'lan'
	option dest 'tailscale'

config forwarding 'ts_wan'
	option src 'tailscale'
	option dest 'wan'
FWEOF
		/etc/init.d/firewall reload >/dev/null 2>&1 || :
	fi

	# Ensure dnsmasq has fallback upstream DNS for tailscaled control-plane resolution
	if ! uci -q get dhcp.@dnsmasq[0].server >/dev/null 2>&1; then
		uci add_list dhcp.@dnsmasq[0].server='223.5.5.5' 2>/dev/null || :
		uci add_list dhcp.@dnsmasq[0].server='119.29.29.29' 2>/dev/null || :
		uci commit dhcp 2>/dev/null || :
	fi
}
INITEOF
chmod 0755 "$STAGE/etc/init.d/u60-custom-apps"
ln -sfn ../init.d/u60-custom-apps "$STAGE/etc/rc.d/S19u60-custom-apps"

# 4. Enable honk & tailscale rc.d symlinks dynamically from their init.d START/STOP
enable_init() {
    local name="$1"
    local f="$STAGE/etc/init.d/$name"
    [ -f "$f" ] || return 0
    chmod 0755 "$f"
    local s k
    s="$(grep -m1 '^START=' "$f" | cut -d= -f2 | tr -dc '0-9' || true)"
    k="$(grep -m1 '^STOP=' "$f" | cut -d= -f2 | tr -dc '0-9' || true)"
    [ -n "$s" ] && ln -sfn "../init.d/$name" "$STAGE/etc/rc.d/S${s}${name}"
    [ -n "$k" ] && ln -sfn "../init.d/$name" "$STAGE/etc/rc.d/K${k}${name}"
}
enable_init honk
enable_init tailscale

echo "==> Repacking enriched rootfs -> $OUT_ROOTFS ..."
mkdir -p "$(dirname "$OUT_ROOTFS")"
tar -C "$STAGE" -czf "$OUT_ROOTFS.tmp" .
mv -f "$OUT_ROOTFS.tmp" "$OUT_ROOTFS"
ls -lh "$OUT_ROOTFS"
echo "==> [OK] Pre-installed honk + doona + tailscale into $OUT_ROOTFS"
