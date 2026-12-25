#!/bin/sh
# ==============================================================================
# ZTE U60 Pro (Mwrt 7.3.9) 一键持久化安装/恢复脚本：
#   - 大鹅 honk + Doona 面板 (含中文 LuCI 插件 + geoip/geosite)
#   - Tailscale + LuCI 中文管理页 (保留 /data/openwrt-custom/tailscale-state 登录态)
#   - 自动配置 tailscale0 防火墙放行、dnsmasq 上游 DNS 与持久化写入
#
# 推荐存放路径（固件升级不丢失）：/data/openwrt-custom/restore-apps.sh
# 使用方法：sh /data/openwrt-custom/restore-apps.sh
# ==============================================================================
set -eu

ROOT="/data/openwrt-custom/current"
HONK_DATA="/data/openwrt-custom/honk-data"
TS_STATE_DIR="/data/openwrt-custom/tailscale-state"
TMP_KMOD_APK="/tmp/u60-builtin-kmods.apk"

[ -d "$ROOT" ] || { echo "[ERR] 未找到 $ROOT，请在 Mwrt 7.3.9 系统内运行！" >&2; exit 1; }
[ -r /sys/kernel/btf/vmlinux ] || { echo "[ERR] 当前内核缺少 /sys/kernel/btf/vmlinux，请先升级带 BTF 的 Mwrt 固件！" >&2; exit 1; }

echo "==> [1/5] 配置 daeuniverse 软件源与公钥..."
mkdir -p /etc/apk/keys /etc/apk/repositories.d "$ROOT/etc/apk/keys" "$ROOT/etc/apk/repositories.d"
cat > /etc/apk/keys/daeuniverse.pem <<'KEYEOF'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAERf20tmNBwLDuBwz+xqRCdbC2ZaRb
NFtMWyDs1/vKUNWxLZ0gfHU0jxR9TV8vs6dGFXaoMeOBxD4S5ZYCYpMicQ==
-----END PUBLIC KEY-----
KEYEOF
cp -pf /etc/apk/keys/daeuniverse.pem "$ROOT/etc/apk/keys/daeuniverse.pem"

cat > /etc/apk/repositories.d/daeuniverse.list <<'REPOEOF'
@daeuniverse https://openwrt.daeuniverse.org/25.12/packages/aarch64_generic/packages.adb
REPOEOF
cp -pf /etc/apk/repositories.d/daeuniverse.list "$ROOT/etc/apk/repositories.d/daeuniverse.list"

echo "==> [2/5] 生成并安装 Linux 7.3.9 内置内核特性虚拟包..."
cat <<'APKEOF' | base64 -d > "$TMP_KMOD_APK"
H4sIAAAAAAAC/+3PvU7DMBAH8Mx5Cr9AKsdxk2bowgBCIOjCjBzn0lhJnWInFeLpcQpCCEEXPiSk/285++7s0y02VxeXN+e30S/iQS7lMQYfI1/mxdv5mE95lmYR49EfmPyoXBj/E0u+X+6f2Hdbq3bE1mzKeVJNph+NTbrdUPs41A7kQqlYZIsycemcqcnrkDqbOxNj2bWx0+NLB+vIWepZQ2qcHHnWDI7d5Zxt3BArp9vwTs0xl/dbsuSMjr15mofzeO+Ggwmfh8s8PbGNpbE3tkseJppofZzwSdd4su51S3VS7ZuTdT24rz440Ni+lmo1qlb5eQtRCFWT1qqhIqOC87Jepo0gLSoqV0VaV0viVKVSZGUjVxkpKcqKRK4znUsu4ggAAAAAAAAAAAAAAAAAAAAAAOC7ngE4hzExACgAAB+LCAAAAAAAAv/twQENAAAAwqD3T20ON6AAAAAAAAAAAACANwOa3h0nACgAAA==
APKEOF

echo "==> [3/5] 持久化安装 honk + doona + tailscale 到 $ROOT 与当前运行环境..."
PKGS="vmlinux-btf-builtin@daeuniverse honk@daeuniverse luci-app-honk@daeuniverse luci-i18n-daeuniverse-zh-cn@daeuniverse tailscale luci-app-tailscale-community luci-i18n-tailscale-community-zh-cn"

apk --root "$ROOT" update
apk --root "$ROOT" add --allow-untrusted "$TMP_KMOD_APK"
# --root 离线目录下没有挂载 /sys，vmlinux-btf-builtin 的 pre-install 会返回非 0，属于正常现象
apk --root "$ROOT" add $PKGS || true

apk update
apk add --allow-untrusted "$TMP_KMOD_APK"
apk add $PKGS
rm -f "$TMP_KMOD_APK"

echo "==> [4/5] 恢复持久化数据目录、防火墙放行与 DNS 配置..."
mkdir -p "$HONK_DATA" "$TS_STATE_DIR" /etc/honk "$ROOT/etc/honk"
chmod 700 "$TS_STATE_DIR"
ln -sfn /usr/share/v2ray/geoip.dat "$HONK_DATA/geoip.dat"
ln -sfn /usr/share/v2ray/geosite.dat "$HONK_DATA/geosite.dat"

# 将 eMMC 持久化目录 /data/openwrt-custom/honk-etc 绑定挂载到 /etc/honk（满足 LuCI 路径校验且重启/刷机不丢）
HONK_ETC="/data/openwrt-custom/honk-etc"
mkdir -p "$HONK_ETC" /etc/honk
if [ ! -s "$HONK_ETC/config.dae" ]; then
    if [ -s "$HONK_DATA/config.dae" ] && [ ! -L "$HONK_DATA/config.dae" ]; then
        cp -pf "$HONK_DATA/config.dae" "$HONK_ETC/config.dae"
    elif [ -s /etc/honk/config.dae ] && [ ! -L /etc/honk/config.dae ]; then
        cp -pf /etc/honk/config.dae "$HONK_ETC/config.dae"
    fi
fi
if [ -s "$HONK_ETC/config.dae" ]; then
    sed -i "s|data_dir:.*|data_dir: '$HONK_DATA'|g" "$HONK_ETC/config.dae" || true
    chmod 600 "$HONK_ETC/config.dae"
fi
if ! grep -q ' /etc/honk ' /proc/mounts 2>/dev/null; then
    mount --bind "$HONK_ETC" /etc/honk
fi
ln -sfn "$HONK_ETC/config.dae" "$HONK_DATA/config.dae"

uci set honk.config.enabled='1'
uci set honk.config.store='file'
uci set honk.config.config_file='/etc/honk/config.dae'
uci set honk.config.data_dir="$HONK_DATA"
uci commit honk
cp -pf /etc/config/honk "$ROOT/etc/config/honk"
cp -pf /etc/config/honk "$HONK_DATA/honk.uci"

# Tailscale 持久化状态路径与关闭 accept_routes（避免与外网子网路由冲突）
uci set tailscale.settings.state_file="$TS_STATE_DIR/tailscaled.state"
uci set tailscale.settings.accept_routes='0'
uci commit tailscale
cp -pf /etc/config/tailscale "$ROOT/etc/config/tailscale"

# 确保 dnsmasq 有上游 DNS（防止 tailscaled 启动时解析控制端域名失败）
if ! uci -q get dhcp.@dnsmasq[0].server >/dev/null 2>&1; then
    uci add_list dhcp.@dnsmasq[0].server='223.5.5.5'
    uci add_list dhcp.@dnsmasq[0].server='119.29.29.29'
    uci commit dhcp
    cp -pf /etc/config/dhcp "$ROOT/etc/config/dhcp"
fi

# 为 tailscale0 添加防火墙放行区域（同时写入内存与持久化分区）
for FW in /etc/config/firewall "$ROOT/etc/config/firewall"; do
    if [ -f "$FW" ] && ! grep -q "option name 'tailscale'" "$FW"; then
        cat >> "$FW" <<'FWEOF'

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
    fi
done

# 开启开机自启并同步到持久化 rc.d
/etc/init.d/honk enable
/etc/init.d/tailscale enable
for L in /etc/rc.d/*honk* /etc/rc.d/*tailscale*; do
    [ -L "$L" ] && cp -a "$L" "$ROOT/etc/rc.d/"
done

echo "==> [5/5] 刷新 LuCI 缓存并重启相关服务..."
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
/etc/init.d/dnsmasq restart
/etc/init.d/firewall restart
/etc/init.d/rpcd restart || true
/etc/init.d/tailscale restart
/etc/init.d/honk restart
sleep 3
sync

LAN_IP="$(uci -q get network.lan.ipaddr 2>/dev/null || echo 192.168.60.1)"
echo "============================================================"
echo "  [OK] 大鹅 honk + Doona + Tailscale 已全部恢复并持久化！"
echo "  • Doona 面板 : http://${LAN_IP}:9527/"
echo "  • LuCI 后台  : http://mwrt.me -> 服务 -> honk / Tailscale"
echo "============================================================"
ps | grep -E 'honk|tailscale' | grep -v grep || true
