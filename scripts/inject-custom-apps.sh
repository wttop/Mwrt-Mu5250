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
EMPTY_DIR="$(mktemp -d "${WORK_DIR:-/tmp}/mwrt-kmods-empty.XXXXXX")"
TMP_KMOD_APK="$(mktemp "${WORK_DIR:-/tmp}/u60-builtin-kmods.XXXXXX.apk")"
SUDO=""
[ "$(id -u)" = "0" ] || SUDO="sudo"
trap '$SUDO rm -rf "$STAGE" "$EMPTY_DIR" "$TMP_KMOD_APK"' EXIT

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

echo "==> Generating native v3 u60-builtin-kmods virtual apk via host apk mkpkg ..."
"$APK_BIN" mkpkg \
    --info "name:u60-builtin-kmods" \
    --info "version:7.3.9-r1" \
    --info "arch:aarch64_generic" \
    --info "description:Built-in Linux 7.3.9 kernel features for U60 Pro" \
    --info "provides:kmod-nfnetlink-queue=7.3.9 kmod-nft-queue=7.3.9 kmod-sched-bpf=7.3.9 kmod-sched-core=7.3.9 kmod-veth=7.3.9" \
    --files "$EMPTY_DIR" \
    --output "$TMP_KMOD_APK"

echo "==> Installing honk + doona + tailscale + LuCI Chinese packages via host apk ..."
$SUDO "$APK_BIN" --root "$STAGE" --arch aarch64_generic update
$SUDO "$APK_BIN" --root "$STAGE" --arch aarch64_generic --scripts=no --allow-untrusted add "$TMP_KMOD_APK"
$SUDO "$APK_BIN" --root "$STAGE" --arch aarch64_generic --scripts=no add \
    vmlinux-btf-builtin@daeuniverse \
    honk@daeuniverse \
    luci-app-honk@daeuniverse \
    luci-i18n-daeuniverse-zh-cn@daeuniverse \
    tailscale \
    luci-app-tailscale-community \
    luci-i18n-tailscale-community-zh-cn
$SUDO chown -R "$(id -u):$(id -g)" "$STAGE"

echo "==> Configuring default persistent paths & boot symlinks ..."
# 1. Honk default UCI config -> file mode + /etc/honk/config.dae (bind-mounted to eMMC at boot)
if [ -f "$STAGE/etc/config/honk" ]; then
    sed -i "s|option enabled .*|option enabled '1'|g" "$STAGE/etc/config/honk"
    sed -i "s|option store .*|option store 'file'|g" "$STAGE/etc/config/honk"
    grep -q "option store" "$STAGE/etc/config/honk" || \
        printf "\toption store 'file'\n" >> "$STAGE/etc/config/honk"
    sed -i "s|option config_file .*|option config_file '/etc/honk/config.dae'|g" "$STAGE/etc/config/honk"
    grep -q "option config_file" "$STAGE/etc/config/honk" || \
        printf "\toption config_file '/etc/honk/config.dae'\n" >> "$STAGE/etc/config/honk"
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
        printf "\n\toption state_file '/data/openwrt-custom/tailscale-state/tailscaled.state'\n" >> "$STAGE/etc/config/tailscale"
    if grep -q "option accept_routes" "$STAGE/etc/config/tailscale"; then
        sed -i "s|option accept_routes .*|option accept_routes '0'|g" "$STAGE/etc/config/tailscale"
    else
        printf "\n\toption accept_routes '0'\n" >> "$STAGE/etc/config/tailscale"
    fi
fi

# 3. Boot-time persistence sync helper (restores honk & tailscale UCI + config.dae,
#    symlinks geoip/geosite, ensures tailscale0 firewall zone & dnsmasq upstream DNS)
mkdir -p "$STAGE/etc/init.d" "$STAGE/etc/rc.d"
cat > "$STAGE/etc/init.d/u60-custom-apps" <<'INITEOF'
#!/bin/sh /etc/rc.common
START=19
STOP=90

start() {
	HONK_DATA="/data/openwrt-custom/honk-data"
	TS_STATE="/data/openwrt-custom/tailscale-state"
	mkdir -p "$HONK_DATA" "$TS_STATE" /etc/honk
	chmod 700 "$TS_STATE" 2>/dev/null || :

	[ -f /usr/share/v2ray/geoip.dat ] && ln -sfn /usr/share/v2ray/geoip.dat "$HONK_DATA/geoip.dat"
	[ -f /usr/share/v2ray/geosite.dat ] && ln -sfn /usr/share/v2ray/geosite.dat "$HONK_DATA/geosite.dat"

	# Bind-mount persistent eMMC dir (/data/openwrt-custom/honk-etc) onto /etc/honk so
	# LuCI & Doona edits to /etc/honk/config.dae persist directly on eMMC across reboots & flashes
	HONK_ETC="/data/openwrt-custom/honk-etc"
	mkdir -p "$HONK_ETC" /etc/honk
	if [ ! -s "$HONK_ETC/config.dae" ]; then
		if [ -s "$HONK_DATA/config.dae" ] && [ ! -L "$HONK_DATA/config.dae" ]; then
			cp -pf "$HONK_DATA/config.dae" "$HONK_ETC/config.dae"
		elif [ -s /etc/honk/config.dae ] && [ ! -L /etc/honk/config.dae ]; then
			cp -pf /etc/honk/config.dae "$HONK_ETC/config.dae"
		fi
	fi
	[ -f "$HONK_ETC/config.dae" ] && chmod 600 "$HONK_ETC/config.dae"
	if ! grep -q ' /etc/honk ' /proc/mounts 2>/dev/null; then
		mount --bind "$HONK_ETC" /etc/honk 2>/dev/null || :
	fi
	ln -sfn "$HONK_ETC/config.dae" "$HONK_DATA/config.dae"

	# Restore persisted honk UCI config, defaulting to file mode + /etc/honk/config.dae
	if [ -s "$HONK_DATA/honk.uci" ]; then
		cp -pf "$HONK_DATA/honk.uci" /etc/config/honk
		chmod 600 /etc/config/honk
	else
		uci set honk.config.store='file' 2>/dev/null || :
		uci set honk.config.config_file='/etc/honk/config.dae' 2>/dev/null || :
		uci set honk.config.data_dir="$HONK_DATA" 2>/dev/null || :
		uci set honk.config.enabled='1' 2>/dev/null || :
		uci commit honk 2>/dev/null || :
	fi

	# Restore persisted tailscale UCI config (preserves port, accept_routes, state_file, etc.)
	if [ -s "$TS_STATE/tailscale.uci" ]; then
		cp -pf "$TS_STATE/tailscale.uci" /etc/config/tailscale
		chmod 644 /etc/config/tailscale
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

stop() {
	# Snapshot live UCI configs back to eMMC before reboot/shutdown
	[ -s /etc/config/honk ] && cp -pf /etc/config/honk /data/openwrt-custom/honk-data/honk.uci 2>/dev/null || :
	[ -s /etc/config/tailscale ] && cp -pf /etc/config/tailscale /data/openwrt-custom/tailscale-state/tailscale.uci 2>/dev/null || :
}
INITEOF
chmod 0755 "$STAGE/etc/init.d/u60-custom-apps"
ln -sfn ../init.d/u60-custom-apps "$STAGE/etc/rc.d/S19u60-custom-apps"
ln -sfn ../init.d/u60-custom-apps "$STAGE/etc/rc.d/K90u60-custom-apps"

# 4. Enable honk & tailscale rc.d symlinks dynamically from their init.d START/STOP
enable_init() {
    local name="$1"
    local f="$STAGE/etc/init.d/$name"
    [ -f "$f" ] || return 0
    chmod 0755 "$f"
    local s k
    s="$(grep -m1 '^START=' "$f" | cut -d= -f2 | tr -dc '0-9' || true)"
    k="$(grep -m1 '^STOP=' "$f" | cut -d= -f2 | tr -dc '0-9' || true)"
    if [ -n "$s" ]; then
        ln -sfn "../init.d/$name" "$STAGE/etc/rc.d/S${s}${name}"
    fi
    if [ -n "$k" ]; then
        ln -sfn "../init.d/$name" "$STAGE/etc/rc.d/K${k}${name}"
    fi
}
enable_init honk
enable_init tailscale

echo "==> Repacking enriched rootfs -> $OUT_ROOTFS ..."
mkdir -p "$(dirname "$OUT_ROOTFS")"
tar -C "$STAGE" -czf "$OUT_ROOTFS.tmp" .
mv -f "$OUT_ROOTFS.tmp" "$OUT_ROOTFS"
ls -lh "$OUT_ROOTFS"
echo "==> [OK] Pre-installed honk + doona + tailscale into $OUT_ROOTFS"
