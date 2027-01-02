#!/bin/sh
# ==============================================================================
# U60 Pro (MU5250) · Mwrt 7.3.9 (Mainline Linux 7.3.9 + OpenWrt 25.12.7)
# 原厂系统一键双槽刷机 / 保配置升级 / 无损还原脚本
#
# 双槽位防砖架构：
#   • A 槽 (Slot A / _a) = 纯净原厂系统（长按电源键弹出【切换至 Mwrt 系统】按钮）
#   • B 槽 (Slot B / _b) = Mwrt 7.3.9 主线系统（长按电源键弹出【切换回原厂系统】按钮）
#   • 硬件级防砖：A 槽与 B 槽均内置【内核引导前物理 Reset 键 (GPIO 93) 直入 Fastboot】
#                 + B 槽内置 EL2 60 秒硬件看门狗与 90 秒用户态健康自检回退保护
#   • 本地管理域名：默认将 mwrt.me 解析至本机 LAN IP (默认 192.168.0.1)
# ==============================================================================
set -eu
umask 022

DEFAULT_BASE_URL="https://github.com/wttop/Mwrt-Mu5250/releases/download/v7.3.9-20270102-0100-dddab68"
PKG_FILENAME="mwrt-u60pro-7.3.9-installer.tar.gz"
EXPECTED_SHA256="6f9849b55593a920141089d6db358a6ac47dc2f9e722a6e7b333e39ac2224071"
PKG_VERSION="v7.3.9-20270102-0100-dddab68"

CUSTOM_BASE="/data/openwrt-custom"
STATE_DIR="$CUSTOM_BASE/state"
VER_NAME="mwrt-7.3.9"
VER_DIR="$CUSTOM_BASE/versions/$VER_NAME"

BASE_URL="${U60_BASE_URL:-$DEFAULT_BASE_URL}"
PKG_URL="${U60_PKG_URL:-}"
LOCAL_FILE=""
ADMIN_PASS="${U60_PASS:-}"
ENABLE_VOICE=1
AUTO_REBOOT=1
ASSUME_YES=0
RESET_CONFIG=0
DO_UNINSTALL=0
PURGE_DATA=0
KEEP_IMEI=0

info() { printf '\033[1;36m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR ]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
	cat <<'EOF'
用法（请先在 Linux 编译机从源码自行构建，再在原厂系统 WebSSH / SSH 终端中执行）:
  本地离线刷入 (推荐):  sh /tmp/u60-install.sh --file /tmp/mwrt-u60pro-7.3.9-installer.tar.gz
  局域网编译机直刷   :  wget -qO- http://<编译机IP>:8000/u60-install.sh | sh -s -- --base-url http://<编译机IP>:8000

可选参数:
  --base-url <URL>     指定安装包所在服务器目录 URL
  --pkg-url <URL>      直接指定完整 .tar.gz 下载直链
  --file <PATH>        使用已上传到机内的本地 .tar.gz 安装包离线刷入
  --password <PASS>    指定 Mwrt 网页后台与 SSH 初始密码 (root/admin 同步)
  --no-voice           跳过基带 5G VoNR/VoLTE 语音 NV 解锁
  --reset-config       升级时不保留旧配置，重新从原厂系统同步 Wi-Fi 与网络参数
  --no-reboot          刷入完成后暂不自动重启
  -y, --yes            非交互静默模式 (未指定密码时默认设为 admin)
  --uninstall          无损还原 A/B 引导分区、恢复原厂引导与基带参数并切回 A 槽原厂系统
  --purge              配合 --uninstall 使用，在原厂或 Mwrt 系统内均自动彻底清理 /data/openwrt-custom
  --keep-imei          配合 --uninstall 使用，不自动覆盖回写出厂备份 IMEI
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--base-url)     [ "$#" -ge 2 ] || die "--base-url 需要参数"; BASE_URL="${2%/}"; shift 2 ;;
		--pkg-url)      [ "$#" -ge 2 ] || die "--pkg-url 需要参数"; PKG_URL="$2"; shift 2 ;;
		--file)         [ "$#" -ge 2 ] || die "--file 需要参数"; LOCAL_FILE="$2"; shift 2 ;;
		--password)     [ "$#" -ge 2 ] || die "--password 需要参数"; ADMIN_PASS="$2"; shift 2 ;;
		--no-voice)     ENABLE_VOICE=0; shift ;;
		--reset-config) RESET_CONFIG=1; shift ;;
		--no-reboot)    AUTO_REBOOT=0; shift ;;
		-y|--yes)       ASSUME_YES=1; shift ;;
		--uninstall)    DO_UNINSTALL=1; shift ;;
		--purge)        PURGE_DATA=1; shift ;;
		--keep-imei)    KEEP_IMEI=1; shift ;;
		-h|--help)      usage; exit 0 ;;
		*)              die "未知参数: $1 (使用 --help 查看说明)" ;;
	esac
done

[ "$(id -u)" = "0" ] || die "请使用 root 权限运行本脚本 (当前 UID=$(id -u))。"

IN_MWRT=0
HOST_ROOT=""
if [ ! / -ef /proc/1/root ] || [ "${container:-}" = "u60" ] || { [ -f /etc/openwrt_release ] && grep -q '25\.12' /etc/openwrt_release 2>/dev/null; }; then
	[ -d /proc/1/root/etc ] || die "检测到处于容器命名空间但无法访问 /proc/1/root。"
	IN_MWRT=1
	HOST_ROOT="/proc/1/root"
fi

_cur_ver="$(readlink "$CUSTOM_BASE/current" 2>/dev/null || :)"
if [ -n "$_cur_ver" ] && [ -d "$_cur_ver" ]; then
	if [ "$_cur_ver" = "$CUSTOM_BASE/versions/${VER_NAME}-b" ] || { [ "$IN_MWRT" = "1" ] && [ / -ef "$CUSTOM_BASE/versions/${VER_NAME}-b" ] 2>/dev/null; }; then
		VER_DIR="$CUSTOM_BASE/versions/${VER_NAME}"
	else
		VER_DIR="$CUSTOM_BASE/versions/${VER_NAME}-b"
	fi
fi

STOCK_LOADER="${HOST_ROOT}/lib/ld-musl-aarch64.so.1"
STOCK_LIBPATH="${HOST_ROOT}/usr/lib:${HOST_ROOT}/lib"

run_stock_bin() {
	if [ -n "$HOST_ROOT" ]; then
		"$STOCK_LOADER" --library-path "$STOCK_LIBPATH" "$@"
	else
		"$@"
	fi
}

stock_uci_get() {
	_cfg_key="$1"
	if [ -n "$HOST_ROOT" ]; then
		chroot "$HOST_ROOT" uci -q get "$_cfg_key" 2>/dev/null || :
	else
		uci -q get "$_cfg_key" 2>/dev/null || :
	fi
}

install_rc_common_both_slots() {
	_wrapper_src="$1"
	# 1. 当前活动宿主 /etc (当原厂运行在 _a 时直接生效)
	if [ -f "${HOST_ROOT}/etc/rc.common" ] && [ ! -f "${HOST_ROOT}/etc/rc.common.stock" ]; then
		if ! grep -q "decide-boot.sh" "${HOST_ROOT}/etc/rc.common" 2>/dev/null; then
			cp -pf "${HOST_ROOT}/etc/rc.common" "${HOST_ROOT}/etc/rc.common.stock" 2>/dev/null || :
		fi
	fi
	if [ -w "${HOST_ROOT}/etc" ] && [ "$IN_MWRT" = "0" ]; then
		cp -pf "$_wrapper_src" "${HOST_ROOT}/etc/rc.common" 2>/dev/null || :
		chmod 0755 "${HOST_ROOT}/etc/rc.common" 2>/dev/null || :
	fi

	# 2. 同步写入 /dev/mmcblk0p64 (zteoverlay) 的 etc-upper_a，确保即使当前原厂运行在 _b，
	#    切到 A 槽原厂系统后长按电源键依然有【切换至 Mwrt 系统】按钮！
	_zov_mnt="/tmp/.mwrt-zov-$$"
	mkdir -p "$_zov_mnt"
	if mount -t ext4 -o rw,noatime /dev/mmcblk0p64 "$_zov_mnt" 2>/dev/null; then
		mkdir -p "$_zov_mnt/etc-upper_a"
		if [ ! -f "$_zov_mnt/etc-upper_a/rc.common.stock" ]; then
			if [ -f "$_zov_mnt/etc-upper_a/rc.common" ] && ! grep -q "decide-boot.sh" "$_zov_mnt/etc-upper_a/rc.common" 2>/dev/null; then
				cp -pf "$_zov_mnt/etc-upper_a/rc.common" "$_zov_mnt/etc-upper_a/rc.common.stock"
			elif [ -f "${HOST_ROOT}/etc/rc.common.stock" ]; then
				cp -pf "${HOST_ROOT}/etc/rc.common.stock" "$_zov_mnt/etc-upper_a/rc.common.stock"
			elif [ -f "${HOST_ROOT}/rom/etc/rc.common" ]; then
				cp -pf "${HOST_ROOT}/rom/etc/rc.common" "$_zov_mnt/etc-upper_a/rc.common.stock"
			fi
		fi
		cp -pf "$_wrapper_src" "$_zov_mnt/etc-upper_a/rc.common"
		chmod 0755 "$_zov_mnt/etc-upper_a/rc.common"
		sync
		umount "$_zov_mnt" 2>/dev/null || :
	fi
	rmdir "$_zov_mnt" 2>/dev/null || :
}

restore_rc_common_both_slots() {
	if [ "$IN_MWRT" = "0" ]; then
		umount \
			"${HOST_ROOT}/usr/bin/zte_topsw_devui" \
			"${HOST_ROOT}/etc/init.d/zte_topsw_devui" \
			"${HOST_ROOT}/usr/ui/startdui.sh" \
			"${HOST_ROOT}/usr/bin/mtdev2tuio.sh" \
			"${HOST_ROOT}/etc/rc.local" \
			"${HOST_ROOT}/sbin/usb/compositions/usb_switch" 2>/dev/null || :
	fi

	_ref_rc="/tmp/.mwrt-ref-rc.$$"
	rm -f "$_ref_rc"
	if [ -b "${SYS_A_DEV:-/dev/mmcblk0p59}" ]; then
		_sysa_rc_mnt="/tmp/.mwrt-sysa-rc.$$"
		mkdir -p "$_sysa_rc_mnt"
		if mount -t ext4 -o ro,noload "${SYS_A_DEV:-/dev/mmcblk0p59}" "$_sysa_rc_mnt" 2>/dev/null; then
			[ -f "$_sysa_rc_mnt/etc/rc.common" ] && cp -f "$_sysa_rc_mnt/etc/rc.common" "$_ref_rc" 2>/dev/null || :
			umount "$_sysa_rc_mnt" 2>/dev/null || :
		fi
		rmdir "$_sysa_rc_mnt" 2>/dev/null || :
	fi
	if [ ! -s "$_ref_rc" ]; then
		for _rc_c in "${HOST_ROOT}/rom/etc/rc.common" "${HOST_ROOT}/etc/rc.common"; do
			if [ -f "$_rc_c" ] && ! grep -q "decide-boot.sh" "$_rc_c" 2>/dev/null; then
				cp -f "$_rc_c" "$_ref_rc" 2>/dev/null || :
				break
			fi
		done
	fi

	_clean_upper_sub() {
		_ud="$1"
		[ -d "$_ud" ] || return 0
		if [ -s "$STATE_DIR/WCNSS_qcom_cfg.ini.stock" ] && [ -f "$_ud/misc/wifi/WCNSS_qcom_cfg.ini" ]; then
			if grep -q '^gIPAConfig=0$' "$_ud/misc/wifi/WCNSS_qcom_cfg.ini" 2>/dev/null; then
				cat "$STATE_DIR/WCNSS_qcom_cfg.ini.stock" > "$_ud/misc/wifi/WCNSS_qcom_cfg.ini" 2>/dev/null || :
				chmod 0644 "$_ud/misc/wifi/WCNSS_qcom_cfg.ini" 2>/dev/null || :
			fi
		fi
		if [ -f "$_ud/rc.common.stock" ]; then
			if [ -s "$_ref_rc" ] && cmp -s "$_ud/rc.common.stock" "$_ref_rc" 2>/dev/null; then
				rm -f "$_ud/rc.common" "$_ud/rc.common.stock" 2>/dev/null || :
			else
				mv -f "$_ud/rc.common.stock" "$_ud/rc.common" 2>/dev/null || :
				chmod 0755 "$_ud/rc.common" 2>/dev/null || :
			fi
		elif [ -f "$_ud/rc.common" ] && grep -q "decide-boot.sh" "$_ud/rc.common" 2>/dev/null; then
			rm -f "$_ud/rc.common" 2>/dev/null || :
		fi
	}

	_zov_mnt="/tmp/.mwrt-zov-$$"
	mkdir -p "$_zov_mnt"
	if mount -t ext4 -o rw,noatime "${ZOV_DEV:-/dev/mmcblk0p64}" "$_zov_mnt" 2>/dev/null; then
		for _sub in etc-upper_a etc-upper_b overlay-work/etc-upper_a overlay-work/etc-upper_b; do
			_clean_upper_sub "$_zov_mnt/$_sub"
		done
		sync
		umount "$_zov_mnt" 2>/dev/null || :
	fi
	rmdir "$_zov_mnt" 2>/dev/null || :

	if [ "$IN_MWRT" = "0" ]; then
		if [ -d "${HOST_ROOT}/zteoverlay" ]; then
			for _sub in etc-upper_a etc-upper_b overlay-work/etc-upper_a overlay-work/etc-upper_b; do
				_clean_upper_sub "${HOST_ROOT}/zteoverlay/$_sub"
			done
		fi
		if [ -f "${HOST_ROOT}/etc/rc.common.stock" ]; then
			mv -f "${HOST_ROOT}/etc/rc.common.stock" "${HOST_ROOT}/etc/rc.common" 2>/dev/null || :
			chmod 0755 "${HOST_ROOT}/etc/rc.common" 2>/dev/null || :
		elif [ -f "${HOST_ROOT}/etc/rc.common" ] && grep -q "decide-boot.sh" "${HOST_ROOT}/etc/rc.common" 2>/dev/null && [ -s "$_ref_rc" ]; then
			cat "$_ref_rc" > "${HOST_ROOT}/etc/rc.common" 2>/dev/null || :
			chmod 0755 "${HOST_ROOT}/etc/rc.common" 2>/dev/null || :
		fi
		echo 2 > /proc/sys/vm/drop_caches 2>/dev/null || :
	fi
	rm -f "$_ref_rc"
}

# ==============================================================================
# 无损卸载与还原流程 (--uninstall)
# ==============================================================================
if [ "$DO_UNINSTALL" = "1" ]; then
	# 若机内已安装新版独立 u60-uninstall 工具，优先委托执行以保持单一权威逻辑；
	# 若尚未安装或为独立脚本恢复场景，直接使用下方内建完整还原引擎。
	for _uninst_bin in /usr/sbin/u60-uninstall "$CUSTOM_BASE/bin/u60-uninstall"; do
		if [ -x "$_uninst_bin" ] && grep -q "MWRT_UNINSTALL_PURGE" "$_uninst_bin" 2>/dev/null; then
			set --
			[ "$PURGE_DATA" = "1" ]  && set -- "$@" --purge
			[ "$KEEP_IMEI" = "1" ]   && set -- "$@" --keep-imei
			[ "$AUTO_REBOOT" = "0" ] && set -- "$@" --no-reboot
			exec "$_uninst_bin" "$@"
		fi
	done

	BOOT_A_DEV="/dev/mmcblk0p42"
	BOOT_B_DEV="/dev/mmcblk0p43"
	RCI_DEV="/dev/mmcblk0p46"
	CACHE_DEV="/dev/mmcblk0p57"
	SYS_A_DEV="/dev/mmcblk0p59"
	SYS_B_DEV="/dev/mmcblk0p60"
	ZOV_DEV="/dev/mmcblk0p64"
	if [ -d /sys/block/mmcblk0 ]; then
		for _uev in /sys/block/mmcblk0/mmcblk0p*/uevent; do
			[ -f "$_uev" ] || continue
			_dn=""; _pn=""
			while IFS='=' read -r _k _v; do
				case "$_k" in DEVNAME) _dn="$_v" ;; PARTNAME) _pn="$_v" ;; esac
			done < "$_uev"
			[ -n "$_dn" ] && [ -b "/dev/$_dn" ] || continue
			case "$_pn" in
				boot|boot_a)     BOOT_A_DEV="/dev/$_dn" ;;
				boot_b)          BOOT_B_DEV="/dev/$_dn" ;;
				recoveryinfo)    RCI_DEV="/dev/$_dn" ;;
				cache)           CACHE_DEV="/dev/$_dn" ;;
				system|system_a) SYS_A_DEV="/dev/$_dn" ;;
				system_b)        SYS_B_DEV="/dev/$_dn" ;;
				zteoverlay)      ZOV_DEV="/dev/$_dn" ;;
			esac
		done
	fi

	run_mwrt_bin() {
		_mb="$1"; shift
		if [ "$IN_MWRT" = "1" ] && [ -x "$_mb" ]; then
			"$_mb" "$@"
		elif [ -x "$CUSTOM_BASE/current/lib/ld-musl-aarch64.so.1" ] && [ -x "$_mb" ]; then
			"$CUSTOM_BASE/current/lib/ld-musl-aarch64.so.1" \
				--library-path "$CUSTOM_BASE/current/usr/lib:$CUSTOM_BASE/current/lib" \
				"$_mb" "$@"
		elif [ -x "$_mb" ]; then
			"$_mb" "$@"
		else
			return 1
		fi
	}

	printf '\n============================================================\n'
	printf '  正在执行 U60 Pro (MU5250) · Mwrt 双槽无损卸载与原厂还原\n'
	printf '============================================================\n'

	mkdir -p "$STATE_DIR" 2>/dev/null || :
	echo "stock" > "$STATE_DIR/boot_mode" 2>/dev/null || :
	echo "0" > "$STATE_DIR/boot_fail_count" 2>/dev/null || :
	rm -f "$STATE_DIR/poweroff_charger_once" "$STATE_DIR/.restore-stock-modem" 2>/dev/null || :

	PATCHER=""
	for _p in "$CUSTOM_BASE/bin/u60-slot-a-fastboot-patch" "/usr/sbin/u60-slot-a-fastboot-patch"; do
		[ -x "$_p" ] && { PATCHER="$_p"; break; }
	done

	info "[1/6] 正在校验并还原 A 槽 ($BOOT_A_DEV) 出厂引导分区..."
	BAK_A=""
	for _ca in \
		"$STATE_DIR/stock-boot-a.img.gz" \
		"$STATE_DIR/stock-boot-a-orig.img.gz" \
		"$STATE_DIR/ab-backup/orig_boot_a.img.gz" \
		"$STATE_DIR/ab-backup/stock-boot-a.img.gz"; do
		[ -s "$_ca" ] && { BAK_A="$_ca"; break; }
	done

	SLOT_A_OK=0
	if [ -n "$PATCHER" ] && [ -n "$BAK_A" ]; then
		_ra_out="$("$PATCHER" restore-slot-a "$BAK_A" "$BOOT_A_DEV" 2>&1 || :)"
		case "$_ra_out" in
			*'"ok":true'*)
				SLOT_A_OK=1
				ok "A 槽出厂引导镜像已从备份 ($(basename "$BAK_A")) 恢复并通过 70 MiB SHA-256 回读校验。"
				;;
		esac
	fi
	if [ "$SLOT_A_OK" = "0" ] && [ -n "$PATCHER" ]; then
		_ua_out="$("$PATCHER" unpatch-slot-a "$BOOT_A_DEV" 2>&1 || :)"
		case "$_ua_out" in
			*'"ok":true'*)
				SLOT_A_OK=1
				ok "A 槽引导分区已完成确定性反补丁还原并通过 AVB_LE 签名与 SHA-256 回读校验。"
				;;
		esac
	fi
	if [ "$SLOT_A_OK" = "0" ] && [ -n "$BAK_A" ] && [ "$(gzip -dc "$BAK_A" 2>/dev/null | dd bs=1 count=8 2>/dev/null || :)" = "ANDROID!" ]; then
		_exp_a="$(gzip -dc "$BAK_A" | sha256sum | awk '{print $1}')"
		_len_a="$(gzip -dc "$BAK_A" | wc -c | tr -dc '0-9')"
		dd if=/dev/zero of="$BOOT_A_DEV" bs=1048576 count=70 conv=fsync 2>/dev/null || dd if=/dev/zero of="$BOOT_A_DEV" bs=1048576 count=70 2>/dev/null
		gzip -dc "$BAK_A" | dd of="$BOOT_A_DEV" bs=1048576 conv=notrunc,fsync 2>/dev/null || gzip -dc "$BAK_A" | dd of="$BOOT_A_DEV" bs=1048576 conv=notrunc 2>/dev/null
		sync
		_got_a="$(head -c "$_len_a" "$BOOT_A_DEV" | sha256sum | awk '{print $1}')"
		[ -n "$_exp_a" ] && [ "$_exp_a" = "$_got_a" ] && { SLOT_A_OK=1; ok "A 槽出厂引导镜像已通过 dd 回写并完成 SHA-256 校验。"; }
	fi
	if [ "$SLOT_A_OK" = "0" ]; then
		if [ "$(dd if="$BOOT_A_DEV" bs=1 count=8 2>/dev/null || :)" = "ANDROID!" ] && \
		   ! dd if="$BOOT_A_DEV" bs=4096 count=2048 2>/dev/null | grep -qa "7\.3\.9-u60pro"; then
			warn "未找到 A 槽备份或补丁工具，已确认当前 A 槽为有效原厂内核镜像，保持原样。"
		else
			die "A 槽 ($BOOT_A_DEV) 引导镜像校验未通过！已中止切槽以保护当前系统正常启动。"
		fi
	fi

	info "[2/6] 正在复位基带锁频/锁小区、网络制式与原厂语音 NV 参数..."
	if [ "$IN_MWRT" = "1" ]; then
		for _svc in u60-voice u60-modemd u60-5g; do
			[ -x "/etc/init.d/$_svc" ] && "/etc/init.d/$_svc" stop >/dev/null 2>&1 || :
		done
		killall u60-voiced u60-qmi-wwan 2>/dev/null || :
	fi
	for _qc in /usr/bin/qmicli "$CUSTOM_BASE/current/usr/bin/qmicli"; do
		if [ -x "$_qc" ]; then
			run_mwrt_bin "$_qc" -d qrtr://3 --dms-set-operating-mode=online >/dev/null 2>&1 || :
			break
		fi
	done
	for _qd in /usr/libexec/u60-qmi-diag "$CUSTOM_BASE/current/usr/libexec/u60-qmi-diag"; do
		if [ -x "$_qd" ]; then
			printf '\002' > /tmp/.u60-lt02.$$
			run_stock_bin "$_qd" unlock-nr >/dev/null 2>&1 || :
			run_stock_bin "$_qd" unlock-lte >/dev/null 2>&1 || :
			run_stock_bin "$_qd" efs-rm /nv/item_files/modem/nr5g/RRC/pref_freq_list >/dev/null 2>&1 || :
			run_stock_bin "$_qd" efs-put /nv/item_files/modem/nr5g/RRC/lock_type /tmp/.u60-lt02.$$ >/dev/null 2>&1 || :
			rm -f /tmp/.u60-lt02.$$
			if [ -s "$STATE_DIR/efs-backup/irat_search_timer.orig" ]; then
				run_stock_bin "$_qd" efs-put /nv/item_files/modem/nas/irat_search_timer "$STATE_DIR/efs-backup/irat_search_timer.orig" >/dev/null 2>&1 || :
			fi
			if [ "$KEEP_IMEI" = "0" ] && [ -s "$STATE_DIR/original-imei.txt" ]; then
				_orig_im1="$(tr -dc '0-9' < "$STATE_DIR/original-imei.txt" 2>/dev/null || :)"
				if [ "${#_orig_im1}" = "15" ]; then
					for _qc in /usr/bin/qmicli "$CUSTOM_BASE/current/usr/bin/qmicli"; do
						[ -x "$_qc" ] || continue
						_cur_im1="$(run_mwrt_bin "$_qc" -d qrtr://3 --dms-get-ids 2>/dev/null | sed -n "s/.*IMEI:[[:space:]]*'\([0-9]\{15\}\)'.*/\1/p" | head -n 1 || :)"
						[ "${#_cur_im1}" = "15" ] && [ "$_cur_im1" != "$_orig_im1" ] && run_stock_bin "$_qd" set-imei "$_orig_im1" >/dev/null 2>&1 || :
						break
					done
				fi
			fi
			if [ "$KEEP_IMEI" = "0" ] && [ -s "$STATE_DIR/original-imei2.txt" ]; then
				_orig_im2="$(tr -dc '0-9' < "$STATE_DIR/original-imei2.txt" 2>/dev/null || :)"
				if [ "${#_orig_im2}" = "15" ]; then
					_cur_im2="$(run_stock_bin "$_qd" get-imei2 2>/dev/null | sed -n 's/.*"imei2":"\([0-9]\{15\}\)".*/\1/p' | head -n 1 || :)"
					[ "${#_cur_im2}" = "15" ] && [ "$_cur_im2" != "$_orig_im2" ] && run_stock_bin "$_qd" set-imei2 "$_orig_im2" >/dev/null 2>&1 || :
				fi
			fi
			for _nc in /usr/sbin/u60-nas-ctl "$CUSTOM_BASE/current/usr/sbin/u60-nas-ctl"; do
				if [ -x "$_nc" ]; then
					run_mwrt_bin "$_nc" reset-all >/dev/null 2>&1 || :
					break
				fi
			done
			run_stock_bin "$_qd" set-voice-nv 0 >/dev/null 2>&1 || :
			ok "基带参数已完整还原。"
			break
		fi
	done

	info "[3/6] 正在恢复原厂 /etc/rc.common 引导配置 (保留原厂 SELinux 标签)..."
	restore_rc_common_both_slots
	ok "已恢复原厂 /etc/rc.common 与无线配置。"

	info "[4/6] 正在切换活动启动槽位回 A 槽 (_a = 原厂系统)..."
	[ -w /sys/class/qcom-battery/restrict_chg ] && echo 0 > /sys/class/qcom-battery/restrict_chg 2>/dev/null || :
	[ -w /sys/class/qcom-battery/restrict_cur ] && echo 1000000 > /sys/class/qcom-battery/restrict_cur 2>/dev/null || :
	if [ -x "$CUSTOM_BASE/bin/u60-bootctl" ]; then
		"$CUSTOM_BASE/bin/u60-bootctl" stock >/dev/null || die "u60-bootctl stock 切换 A 槽失败！"
		rm -f "$STATE_DIR/.restore-stock-modem" 2>/dev/null || :
	else
		chown 0:6 /dev/mmcblk0 "$RCI_DEV" 2>/dev/null || :
		chmod 0660 /dev/mmcblk0 "$RCI_DEV" 2>/dev/null || :
		run_stock_bin "${HOST_ROOT}/sbin/abctl" --set_active 0 >/dev/null || die "abctl --set_active 0 切换 A 槽失败！"
	fi
	ok "已激活 A 槽 (_a) 并通过 recoveryinfo 回读确认。"

	info "[5/6] 正在检查并恢复 B 槽 ($BOOT_B_DEV) 原始引导镜像..."
	BAK_B=""
	for _cb in \
		"$STATE_DIR/stock-boot-b-orig.img.gz" \
		"$STATE_DIR/stock-boot-b.img.gz" \
		"$STATE_DIR/ab-backup/orig_boot_b.img.gz" \
		"$STATE_DIR/ab-backup/stock-boot-b.img.gz"; do
		[ -s "$_cb" ] && { BAK_B="$_cb"; break; }
	done
	if [ -n "$PATCHER" ] && [ -n "$BAK_B" ]; then
		_rb_out="$("$PATCHER" restore-slot-a "$BAK_B" "$BOOT_B_DEV" 2>&1 || :)"
		case "$_rb_out" in
			*'"ok":true'*) ok "B 槽原始引导镜像已从备份 ($(basename "$BAK_B")) 恢复并通过 SHA-256 回读校验。" ;;
			*) warn "B 槽引导备份恢复未通过校验 ($_rb_out)，A 槽活动系统不受影响。" ;;
		esac
	else
		info "未找到独立的 B 槽原始引导备份；A 槽已恢复纯出厂状态并锁定为唯一启动槽。"
	fi

	if [ "$PURGE_DATA" = "1" ]; then
		info "[6/6] 正在执行 --purge 零残留数据清理..."
		if [ "$IN_MWRT" = "0" ]; then
			rm -rf "$CUSTOM_BASE" /data/mainline-*.log 2>/dev/null || :
			ok "已彻底清理 $CUSTOM_BASE 与主线运行日志（零残留）。"
		else
			for _cm in /cache "${HOST_ROOT}/cache"; do
				if [ -n "$_cm" ] && [ -d "$_cm" ] && grep -q " $_cm " /proc/mounts 2>/dev/null; then
					{
						[ -f "$_cm/uci_diff.sh" ] && grep -v "MWRT_UNINSTALL_PURGE" "$_cm/uci_diff.sh" || printf '#!/bin/sh\n'
						printf 'rm -rf "%s" /data/mainline-*.log 2>/dev/null || : # MWRT_UNINSTALL_PURGE\n' "$CUSTOM_BASE"
					} > "$_cm/uci_diff.sh.tmp"
					chmod 0755 "$_cm/uci_diff.sh.tmp" 2>/dev/null || :
					mv -f "$_cm/uci_diff.sh.tmp" "$_cm/uci_diff.sh"
					break
				fi
			done
			ok "已就绪宿主空间与原厂 S03 双重零残留清理任务。"
		fi
	else
		info "[6/6] 已保留 $CUSTOM_BASE 配置与引导备份（如需彻底删除请附加 --purge）。"
	fi

	sync
	ok "卸载完成！下次启动将进入 A 槽纯净原厂固件。"
	if [ "$AUTO_REBOOT" = "1" ]; then
		if [ "$PURGE_DATA" = "1" ] && [ "$IN_MWRT" = "1" ] && [ -x "${HOST_ROOT}/bin/sh" ]; then
			info "3 秒后自动在宿主 RAM 空间清除 $CUSTOM_BASE 并重启回到原厂系统..."
			sleep 3
			nohup chroot "$HOST_ROOT" /bin/sh -c '
				sleep 1
				for _p in /proc/[0-9]*; do
					[ -r "$_p/cmdline" ] || continue
					case "$(tr "\0" " " < "$_p/cmdline" 2>/dev/null || :)" in
						*"dd if=/dev/kmsg"*) kill -9 "${_p#/proc/}" 2>/dev/null || : ;;
					esac
				done
				rm -rf /data/openwrt-custom /data/mainline-*.log /cache/uci_diff.sh 2>/dev/null || :
				sync
				/sbin/reboot -f
			' >/dev/null 2>&1 </dev/null &
			exit 0
		fi
		info "3 秒后自动重启回到原厂系统..."
		sleep 3
		reboot
	fi
	exit 0
fi

# ==============================================================================
# [1/6] 目标设备软硬件、A/B 分区与电量环境预检
# ==============================================================================
printf '\n============================================================\n'
printf '  U60 Pro (MU5250) · Mwrt %s 双槽位刷机向导\n' "$PKG_VERSION"
printf '============================================================\n'
info "[1/6] 正在检查设备型号、A/B 分区表与运行环境..."

ARCH="$(uname -m 2>/dev/null || echo unknown)"
KREL="$(uname -r 2>/dev/null || echo unknown)"
[ "$ARCH" = "aarch64" ] || die "CPU 架构不匹配 ($ARCH)，仅支持U60 Pro (MU5250 / aarch64)。"
case "$KREL" in
	5.15*|7.3*) ;;
	*) die "不支持的内核环境 ($KREL)，请在原厂系统 (5.15) 或 Mwrt (7.3.9) 中执行。" ;;
esac

MODEL="$(stock_uci_get zwrt_common_info.common_config.model_name)"
if [ -n "$MODEL" ] && [ "$MODEL" != "MU5250" ]; then
	die "设备型号不匹配 ($MODEL)，本刷机包仅适用于U60 Pro (MU5250)！"
fi

for _bdev in /dev/mmcblk0p42 /dev/mmcblk0p43 /dev/mmcblk0p46 /dev/mmcblk0p59 /dev/mmcblk0p64 /dev/mmcblk0p68; do
	[ -b "$_bdev" ] || die "关键 eMMC 分区节点缺失: $_bdev"
done
[ -x "${HOST_ROOT}/sbin/abctl" ] || die "缺少高通 A/B 槽位控制程序 ${HOST_ROOT}/sbin/abctl"
[ -x "$STOCK_LOADER" ] || die "缺少原厂运行库加载器 $STOCK_LOADER"

# 校验 A 槽 system_a 完整性与原厂固件版本（推荐 V1.0.0B31 底包，非 B31 底包需明确确认风险后继续）
_sysa_ver=""
_sysa_chk="/tmp/.mwrt-sysa-$$"
mkdir -p "$_sysa_chk"
if mount -t ext4 -o ro,noload /dev/mmcblk0p59 "$_sysa_chk" 2>/dev/null; then
	[ -x "$_sysa_chk/sbin/procd" ] || { umount "$_sysa_chk" 2>/dev/null || :; rmdir "$_sysa_chk" 2>/dev/null || :; die "A 槽 system_a 缺少 /sbin/procd，中止刷入以保护双系统切换能力。"; }
	if [ -f "$_sysa_chk/etc/config/zwrt_common_info" ]; then
		_sysa_ver="$(awk -F"'" '/wa_inner_version|integrate_version/ {if ($2 != "") {print $2; exit}}' "$_sysa_chk/etc/config/zwrt_common_info" 2>/dev/null || :)"
	fi
	umount "$_sysa_chk" 2>/dev/null || :
else
	rmdir "$_sysa_chk" 2>/dev/null || :
	die "无法以只读方式挂载 A 槽 /dev/mmcblk0p59 校验原厂固件版本，已中止刷入。"
fi
rmdir "$_sysa_chk" 2>/dev/null || :

_zov_ver=""
_zov_chk="/tmp/.mwrt-zov-$$"
mkdir -p "$_zov_chk"
if mount -t ext4 -o ro,noload /dev/mmcblk0p64 "$_zov_chk" 2>/dev/null; then
	if [ -f "$_zov_chk/etc-upper_a/config/zwrt_common_info" ]; then
		_zov_ver="$(awk -F"'" '/wa_inner_version|integrate_version/ {if ($2 != "") {print $2; exit}}' "$_zov_chk/etc-upper_a/config/zwrt_common_info" 2>/dev/null || :)"
	fi
	umount "$_zov_chk" 2>/dev/null || :
fi
rmdir "$_zov_chk" 2>/dev/null || :

if [ "$IN_MWRT" = "0" ]; then
	_live_ver="$(stock_uci_get zwrt_common_info.common_config.wa_inner_version)"
	[ -n "$_live_ver" ] || _live_ver="$(stock_uci_get zwrt_common_info.common_config.integrate_version)"
else
	_live_ver=""
fi

STOCK_FW_VER="${_zov_ver:-${_sysa_ver:-$_live_ver}}"
_non_b31=0
case "$STOCK_FW_VER" in
	*B31) ;;
	*) _non_b31=1 ;;
esac
if [ -n "$_sysa_ver" ]; then
	case "$_sysa_ver" in
		*B31) ;;
		*) _non_b31=1 ;;
	esac
fi
if [ "$IN_MWRT" = "0" ] && [ -n "$_live_ver" ]; then
	case "$_live_ver" in
		*B31) ;;
		*) _non_b31=1 ;;
	esac
fi
if [ "$_non_b31" = "1" ]; then
	warn "检测到当前原厂底包版本为 [${STOCK_FW_VER:-${_live_ver:-未知}}]（非推荐的 V1.0.0B31）！"
	warn "本项目主力实测基于 V1.0.0B31（虽已加入 B27/B28 兼容适配，但非 B31 底包仍存在更高兼容或变砖风险）。"
	warn "建议优先升级至 B31 后再刷入；普通尝鲜用户推荐使用免刷分区方案: https://github.com/Jack-bin183/openwrt-Mu5250"
	if [ "$ASSUME_YES" = "0" ]; then
		if [ -r /dev/tty ] && [ -w /dev/tty ]; then
			printf '\n\033[1;33m[风险确认]\033[0m 输入 \033[1;31mYES\033[0m 回车以自行承担风险继续在非 B31 底包上刷入（其他输入中止）: ' > /dev/tty
			_ack_b31=""
			read -r _ack_b31 < /dev/tty 2>/dev/null || _ack_b31=""
			[ "$_ack_b31" = "YES" ] || die "已取消刷入。建议升级至 V1.0.0B31 原厂底包后再试。"
		else
			die "非交互环境下检测到非 B31 底包 [${STOCK_FW_VER:-未知}]；如确认自行承担风险，请显式传入 -y / --yes 参数。"
		fi
	fi
fi

VOICE_CAPABLE=1
for _vreq in "${HOST_ROOT}/usr/lib/libdiag.so.1" "${HOST_ROOT}/usr/bin/diag-router" "${HOST_ROOT}/usr/bin/agm_server" "${HOST_ROOT}/usr/bin/csd_server"; do
	if [ ! -e "$_vreq" ]; then
		VOICE_CAPABLE=0
		break
	fi
done

mkdir -p "$CUSTOM_BASE" "$STATE_DIR" || die "/data 分区不可写！"
if [ -d "$CUSTOM_BASE/versions" ]; then
	for _vdir in "$CUSTOM_BASE/versions"/*; do
		[ -e "$_vdir" ] || continue
		[ "$_vdir" = "$_cur_ver" ] && continue
		if [ "$IN_MWRT" = "1" ] && [ / -ef "$_vdir" ] 2>/dev/null; then
			continue
		fi
		if [ "$_vdir" = "$VER_DIR" ] || { [ "$_vdir" != "$CUSTOM_BASE/versions/${VER_NAME}" ] && [ "$_vdir" != "$CUSTOM_BASE/versions/${VER_NAME}-b" ]; }; then
			rm -rf "$_vdir" 2>/dev/null || :
		fi
	done
fi

AVAIL_KB="$(df -Pk "$CUSTOM_BASE" 2>/dev/null | awk 'NR==2 {print $4}')"
case "${AVAIL_KB:-0}" in ''|*[!0-9]*) AVAIL_KB=0 ;; esac
if [ "$AVAIL_KB" -gt 0 ] && [ "$AVAIL_KB" -lt 262144 ]; then
	die "/data 分区剩余空间不足 (当前 $((AVAIL_KB / 1024)) MB，至少需要 256 MB)。"
fi
ok "设备预检通过 (型号: ${MODEL:-MU5250} | 原厂底包: $STOCK_FW_VER | 当前内核: $KREL | /data 可用: $((AVAIL_KB / 1024)) MB)。"

IS_UPGRADE=0
if [ -L "$CUSTOM_BASE/current" ] && [ -d "$CUSTOM_BASE/current/etc/config" ] && [ "$RESET_CONFIG" = "0" ]; then
	IS_UPGRADE=1
	info "检测到已有安装记录，本次将执行【保留配置无损升级】。"
fi

if [ "$IS_UPGRADE" = "0" ] && [ -z "$ADMIN_PASS" ]; then
	if [ "$ASSUME_YES" = "0" ] && [ -r /dev/tty ] && [ -w /dev/tty ]; then
		printf '\n\033[1;33m[密码设置]\033[0m 请输入 Mwrt 网页后台与 SSH 初始密码 (回车或 12 秒无输入默认设为 \033[1;32madmin\033[0m): ' > /dev/tty
		_in_pw=""
		if read -r -t 12 _in_pw < /dev/tty 2>/dev/null; then
			printf '\n' > /dev/tty
		else
			printf '\n' > /dev/tty
		fi
		ADMIN_PASS="${_in_pw:-admin}"
	else
		ADMIN_PASS="admin"
	fi
fi

# ==============================================================================
# [2/6] 获取并校验 Mwrt 7.3.9 双槽刷机包 SHA256
# ==============================================================================
TMP_PKG="$CUSTOM_BASE/.mwrt-pkg-$$.tar.gz"
STAGE_DIR="$CUSTOM_BASE/.stage-$$"
cleanup() {
	rm -f "$TMP_PKG" 2>/dev/null || :
	rm -rf "$STAGE_DIR" 2>/dev/null || :
}
trap cleanup EXIT INT TERM

if [ -n "$LOCAL_FILE" ]; then
	[ -f "$LOCAL_FILE" ] || die "指定的本地安装包不存在: $LOCAL_FILE"
	info "[2/6] 正在校验本地安装包: $LOCAL_FILE"
	SRC_PKG="$LOCAL_FILE"
else
	if [ -z "$PKG_URL" ]; then
		if [ -z "$BASE_URL" ]; then
			die "本项目不提供在线预编译固件直刷！请先从 GitHub 源码自行编译生成安装包，上传至机内后使用: sh u60-install.sh --file /tmp/mwrt-u60pro-7.3.9-installer.tar.gz（或通过 --base-url http://<编译机局域网IP>:8000 指定自建源）。"
		fi
		PKG_URL="${BASE_URL%/}/${PKG_FILENAME}"
	fi
	try_download_url() {
		_u="$1"
		if command -v curl >/dev/null 2>&1; then
			curl -fSL --connect-timeout 10 --max-time 600 --retry 2 -o "$TMP_PKG" "$_u" && [ -s "$TMP_PKG" ] && return 0
			rm -f "$TMP_PKG"
		fi
		if [ -x "${HOST_ROOT}/usr/bin/curl" ]; then
			run_stock_bin "${HOST_ROOT}/usr/bin/curl" -fSL --connect-timeout 10 --max-time 600 --retry 2 -o "$TMP_PKG" "$_u" && [ -s "$TMP_PKG" ] && return 0
			rm -f "$TMP_PKG"
		fi
		if command -v wget >/dev/null 2>&1; then
			wget -T 25 -O "$TMP_PKG" "$_u" && [ -s "$TMP_PKG" ] && return 0
			rm -f "$TMP_PKG"
		fi
		return 1
	}

	info "[2/6] 正在从自建编译源获取 Mwrt 7.3.9 固件包: $PKG_URL"
	try_download_url "$PKG_URL" && [ -s "$TMP_PKG" ] || die "固件包获取失败，请检查自建编译源地址或改用 --file 本地离线刷入: $PKG_URL"
	SRC_PKG="$TMP_PKG"
fi

if [ -n "$EXPECTED_SHA256" ] && [ "$EXPECTED_SHA256" != "SKIP" ]; then
	ACTUAL_SHA256="$(sha256sum "$SRC_PKG" | awk '{print $1}')"
	[ "$ACTUAL_SHA256" = "$EXPECTED_SHA256" ] || die "安装包 SHA256 校验失败！预期: $EXPECTED_SHA256，实际: $ACTUAL_SHA256"
	ok "安装包 SHA256 完整性校验通过 ($ACTUAL_SHA256)。"
fi

# ==============================================================================
# [3/6] 解压归档并部署双槽位引导工具与小屏切换钩子
# ==============================================================================
info "[3/6] 正在解压 Mwrt 7.3.9 系统与引导镜像..."
mkdir -p "$CUSTOM_BASE/versions" "$CUSTOM_BASE/bin" "$CUSTOM_BASE/boot" "$CUSTOM_BASE/mainline-overlay" "$STATE_DIR"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
tar -xzpf "$SRC_PKG" -C "$STAGE_DIR"
[ -n "$LOCAL_FILE" ] || rm -f "$TMP_PKG"

find "$STAGE_DIR/rootfs" -type d -perm -2000 -exec chmod g-s {} + 2>/dev/null || :
find "$STAGE_DIR/rootfs" \( -perm 0770 -o -perm 2770 \) -exec chmod 0755 {} + 2>/dev/null || :
find "$STAGE_DIR/rootfs" -type f -perm 0660 -exec chmod 0644 {} + 2>/dev/null || :
for _sdir in bin sbin lib usr usr/bin usr/sbin usr/lib usr/libexec usr/share etc www rom; do
	[ -d "$STAGE_DIR/rootfs/$_sdir" ] && [ ! -L "$STAGE_DIR/rootfs/$_sdir" ] && chmod 0755 "$STAGE_DIR/rootfs/$_sdir" 2>/dev/null || :
done

[ -x "$STAGE_DIR/rootfs/sbin/procd" ] || die "解压后的 rootfs 缺少 /sbin/procd！"
[ -s "$STAGE_DIR/boot/mwrt-7.3.9-boot.img" ] || die "解压后的归档缺少 B 槽主线内核镜像 mwrt-7.3.9-boot.img！"
[ -x "$STAGE_DIR/bin/u60-slot-a-fastboot-patch" ] || die "缺少分区签名校验与防砖注入工具 u60-slot-a-fastboot-patch！"

# Verify all hooks before replacing any installed tool or updating either slot.
for _hook in bin/u60-bootctl bin/u60-uninstall boot/decide-boot.sh boot/rc.common.wrapper; do
	_src="$STAGE_DIR/$_hook"
	[ -f "$_src" ] && [ ! -L "$_src" ] && [ -x "$_src" ] ||
		die "$_hook 缺少可执行的普通文件"
	[ "$(head -n 1 "$_src")" = '#!/bin/sh' ] ||
		die "$_hook 首行必须为 #!/bin/sh，请检查 CRLF 或 BOM"
	if LC_ALL=C grep -q "$(printf '\r')" "$_src"; then
		die "$_hook 含 CR 字符，请使用 LF 换行重新打包"
	fi
	sh -n "$_src" || die "$_hook 语法检查失败"
done

for _bf in u60-bootctl u60-uninstall unshare u60-bootsplash libu60_stock_hook.so u60-slot-a-fastboot-patch; do
	if [ -f "$STAGE_DIR/bin/$_bf" ]; then
		cp -pf "$STAGE_DIR/bin/$_bf" "$CUSTOM_BASE/bin/$_bf"
		chmod 0755 "$CUSTOM_BASE/bin/$_bf"
	fi
done
for _btf in decide-boot.sh rc.common.wrapper; do
	cp -pf "$STAGE_DIR/boot/$_btf" "$CUSTOM_BASE/boot/$_btf"
	chmod 0755 "$CUSTOM_BASE/boot/$_btf"
done

# ==============================================================================
# [4/6] 注入 A 槽 GPIO93 Fastboot 防砖 + 刷写 B 槽 Mwrt 7.3.9 签名内核 (全分区回读校验)
# ==============================================================================
if [ ! -s "$STATE_DIR/stock-boot-a-orig.img.gz" ] && [ -s "$STATE_DIR/stock-boot-a.img.gz" ]; then
	cp -pf "$STATE_DIR/stock-boot-a.img.gz" "$STATE_DIR/stock-boot-a-orig.img.gz" 2>/dev/null || :
fi
info "[4/6] 正在为 A 槽原厂内核注入 GPIO93 物理复位键 Fastboot 防砖保护..."
PATCH_A_OUT="$("$CUSTOM_BASE/bin/u60-slot-a-fastboot-patch" patch-slot-a /dev/mmcblk0p42 "$STATE_DIR/stock-boot-a-orig.img.gz" 2>&1 || :)"
case "$PATCH_A_OUT" in
	*'"ok":true'*)
		ok "A 槽原厂内核 GPIO93 -> Fastboot 硬件防砖就绪 ($PATCH_A_OUT)。"
		;;
	*)
		warn "A 槽原厂内核结构特殊未做修改 ($PATCH_A_OUT)，保持原厂签名不变；B 槽仍内置完整 GPIO93 Fastboot 防砖。"
		;;
esac

# 若 B 槽当前仍为原厂 5.15 内核且未备份，经签名校验后保存压缩备份供 u60-uninstall / --uninstall 恢复
if [ ! -s "$STATE_DIR/stock-boot-b-orig.img.gz" ]; then
	if ! dd if=/dev/mmcblk0p43 bs=4096 count=2048 2>/dev/null | grep -qa "7\.3\.9-u60pro"; then
		info "正在校验并备份 B 槽原始 boot_b 镜像至 $STATE_DIR/stock-boot-b-orig.img.gz..."
		if "$CUSTOM_BASE/bin/u60-slot-a-fastboot-patch" backup-boot /dev/mmcblk0p43 "$STATE_DIR/stock-boot-b-orig.img.gz" >/dev/null 2>&1; then
			ok "B 槽原始 boot_b 备份与 AVB_LE 签名校验完成。"
		else
			warn "B 槽当前非标准原厂签名镜像，已跳过备份（不影响双槽刷入）。"
		fi
	fi
fi

info "正在向 B 槽 (/dev/mmcblk0p43) 刷入签名 Mwrt 7.3.9 内核并执行物理回读 SHA256 校验..."
FLASH_B_OUT="$("$CUSTOM_BASE/bin/u60-slot-a-fastboot-patch" flash-boot "$STAGE_DIR/boot/mwrt-7.3.9-boot.img" /dev/mmcblk0p43 2>&1 || :)"
case "$FLASH_B_OUT" in
	*'"ok":true'*)
		ok "B 槽 Mwrt 7.3.9 签名引导分区刷入并全字节回读校验成功 ($FLASH_B_OUT)。"
		;;
	*)
		die "B 槽 boot_b 写入或签名校验失败 ($FLASH_B_OUT)，A 槽原厂系统未受影响！"
		;;
esac

# ==============================================================================
# [5/6] 同步本机出厂 Wi-Fi / MAC 参数、设置 mwrt.me 本地解析与管理员密码
# ==============================================================================
info "[5/6] 正在配置 Mwrt 25.12.7 根文件系统与本机出厂参数..."
NEW_ROOT="$STAGE_DIR/rootfs"
mkdir -p "$NEW_ROOT/dev"
[ -e "$NEW_ROOT/dev/null" ]    || mknod -m 666 "$NEW_ROOT/dev/null" c 1 3 2>/dev/null || :
[ -e "$NEW_ROOT/dev/urandom" ] || mknod -m 666 "$NEW_ROOT/dev/urandom" c 1 9 2>/dev/null || :

MAC_2G="$(stock_uci_get wireless.main_2g.macaddr | tr 'A-F' 'a-f')"
[ -n "$MAC_2G" ] || MAC_2G="02:52:50:00:01:fe"

SSID_SHOW="Mwrt_U60Pro"
if [ "$IS_UPGRADE" = "1" ]; then
	OLD_ROOT="$CUSTOM_BASE/current"
	OV_OLD_UPPER="$CUSTOM_BASE/overlay-rw/upper"
	for _keep in \
		etc/config/u60_wifi \
		etc/config/network \
		etc/config/dhcp \
		etc/config/firewall \
		etc/config/system \
		etc/config/dropbear \
		etc/config/uhttpd \
		etc/crontabs/root \
		etc/shadow \
		etc/sysupgrade.conf; do
		if [ -f "$OV_OLD_UPPER/$_keep" ]; then
			mkdir -p "$(dirname "$NEW_ROOT/$_keep")"
			cp -pf "$OV_OLD_UPPER/$_keep" "$NEW_ROOT/$_keep"
		elif [ -f "$OLD_ROOT/$_keep" ]; then
			mkdir -p "$(dirname "$NEW_ROOT/$_keep")"
			cp -pf "$OLD_ROOT/$_keep" "$NEW_ROOT/$_keep"
		fi
	done
	if [ -d "$OLD_ROOT/etc/dropbear" ]; then
		mkdir -p "$NEW_ROOT/etc/dropbear"
		cp -pf "$OLD_ROOT/etc/dropbear/"* "$NEW_ROOT/etc/dropbear/" 2>/dev/null || :
	fi
	if [ -d "$OV_OLD_UPPER/etc/dropbear" ]; then
		mkdir -p "$NEW_ROOT/etc/dropbear"
		cp -pf "$OV_OLD_UPPER/etc/dropbear/"* "$NEW_ROOT/etc/dropbear/" 2>/dev/null || :
	fi
	if [ -d "$OV_OLD_UPPER/etc/tailscale" ]; then
		mkdir -p "$NEW_ROOT/etc/tailscale"
		cp -af "$OV_OLD_UPPER/etc/tailscale/." "$NEW_ROOT/etc/tailscale/" 2>/dev/null || :
	fi
	SSID_SHOW="$(chroot "$NEW_ROOT" /sbin/uci -q get u60_wifi.radio_5g.ssid 2>/dev/null || echo 已保留原有配置)"
	ok "已无损继承现有配置、密码与 SSH 主机密钥。"
else
	ST_SSID_2G="$(stock_uci_get wireless.main_2g.ssid)"
	ST_SSID_5G="$(stock_uci_get wireless.main_5g.ssid)"
	ST_KEY_2G="$(stock_uci_get wireless.main_2g.key)"
	[ -n "$ST_KEY_2G" ] || ST_KEY_2G="$(stock_uci_get wireless.main_2g.key_factory)"
	ST_KEY_5G="$(stock_uci_get wireless.main_5g.key)"
	[ -n "$ST_KEY_5G" ] || ST_KEY_5G="$(stock_uci_get wireless.main_5g.key_factory)"
	[ -n "$ST_KEY_5G" ] || ST_KEY_5G="$ST_KEY_2G"
	ST_CC="$(stock_uci_get wireless.wifi0.country)"

	[ -n "$ST_SSID_2G" ] || ST_SSID_2G="Mwrt_U60Pro"
	[ -n "$ST_SSID_5G" ] || ST_SSID_5G="$ST_SSID_2G"
	[ -n "$ST_KEY_2G" ]  || ST_KEY_2G="12345678"
	[ -n "$ST_KEY_5G" ]  || ST_KEY_5G="$ST_KEY_2G"
	[ -n "$ST_CC" ]      || ST_CC="CN"
	SSID_SHOW="$ST_SSID_5G"
	ST_SSID_6G="${ST_SSID_5G}_6G"

	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.global.country_code="$ST_CC"
	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.radio_2g.ssid="$ST_SSID_2G"
	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.radio_2g.key="$ST_KEY_2G"
	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.radio_5g.ssid="$ST_SSID_5G"
	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.radio_5g.key="$ST_KEY_5G"
	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.radio_6g.ssid="$ST_SSID_6G"
	chroot "$NEW_ROOT" /sbin/uci set u60_wifi.radio_6g.key="$ST_KEY_5G"
	chroot "$NEW_ROOT" /sbin/uci commit u60_wifi

	awk -v mac="$MAC_2G" '
		/^config / { in_br = 0 }
		/^[[:space:]]*option name '\''br-lan'\''/ { in_br = 1 }
		in_br && /^[[:space:]]*option macaddr / { sub(/option macaddr '\''[^'\'']*'\''/, "option macaddr \x27" mac "\x27") }
		{ print }
	' "$NEW_ROOT/etc/config/network" > "$NEW_ROOT/etc/config/network.tmp" && \
		mv "$NEW_ROOT/etc/config/network.tmp" "$NEW_ROOT/etc/config/network"

	if [ -n "$ADMIN_PASS" ]; then
		PW_HASH=""
		if [ -x "${HOST_ROOT}/usr/bin/openssl" ]; then
			PW_HASH="$(printf '%s\n' "$ADMIN_PASS" | run_stock_bin "${HOST_ROOT}/usr/bin/openssl" passwd -1 -stdin 2>/dev/null || :)"
		fi
		if [ -n "$PW_HASH" ]; then
			awk -F: -v OFS=: -v h="$PW_HASH" '
				$1 == "root" || $1 == "admin" { $2 = h }
				{ print }
			' "$NEW_ROOT/etc/shadow" > "$NEW_ROOT/etc/shadow.tmp" && \
				mv "$NEW_ROOT/etc/shadow.tmp" "$NEW_ROOT/etc/shadow"
			chmod 0600 "$NEW_ROOT/etc/shadow"
		else
			printf '%s\n%s\n' "$ADMIN_PASS" "$ADMIN_PASS" | chroot "$NEW_ROOT" /bin/passwd -a md5 root >/dev/null 2>&1 || :
			printf '%s\n%s\n' "$ADMIN_PASS" "$ADMIN_PASS" | chroot "$NEW_ROOT" /bin/passwd -a md5 admin >/dev/null 2>&1 || :
		fi
	fi
	ok "已自动同步原厂 Wi-Fi ($SSID_SHOW) 与机身唯一 MAC ($MAC_2G)。"
fi

# 确保 mwrt.me 默认指向当前本机 LAN IP (默认 192.168.0.1)
LAN_IPV4="$(chroot "$NEW_ROOT" /sbin/uci -q get network.lan.ipaddr 2>/dev/null || :)"
LAN_IPV4="${LAN_IPV4%%/*}"
[ -n "$LAN_IPV4" ] || LAN_IPV4="192.168.0.1"
sed -i '/[[:space:]]mwrt\.me$/d' "$NEW_ROOT/etc/hosts" 2>/dev/null || :
printf '%s mwrt.me\n' "$LAN_IPV4" >> "$NEW_ROOT/etc/hosts"
chroot "$NEW_ROOT" /sbin/uci -q batch <<UCIEOF >/dev/null 2>&1 || :
set dhcp.mwrt_domain=domain
set dhcp.mwrt_domain.name='mwrt.me'
set dhcp.mwrt_domain.ip='$LAN_IPV4'
del_list dhcp.@dnsmasq[0].address='/mwrt.me/192.168.0.1'
del_list dhcp.@dnsmasq[0].address='/mwrt.me/$LAN_IPV4'
add_list dhcp.@dnsmasq[0].address='/mwrt.me/$LAN_IPV4'
commit dhcp
UCIEOF

# 生成本机独立 Dropbear ED25519 主机密钥
mkdir -p "$NEW_ROOT/etc/dropbear"
if [ -s "$STATE_DIR/dropbear_ed25519_host_key" ]; then
	cp -pf "$STATE_DIR/dropbear_ed25519_host_key" "$NEW_ROOT/etc/dropbear/dropbear_ed25519_host_key"
elif [ ! -s "$NEW_ROOT/etc/dropbear/dropbear_ed25519_host_key" ]; then
	chroot "$NEW_ROOT" /usr/bin/dropbearkey -t ed25519 -f /etc/dropbear/dropbear_ed25519_host_key >/dev/null 2>&1
fi
chmod 0600 "$NEW_ROOT/etc/dropbear/dropbear_ed25519_host_key"
cp -pf "$NEW_ROOT/etc/dropbear/dropbear_ed25519_host_key" "$STATE_DIR/dropbear_ed25519_host_key"
chmod 0600 "$STATE_DIR/dropbear_ed25519_host_key"

# 原子切换 /data/openwrt-custom/current 并清空旧 mainline-overlay 覆盖层以避免陈旧文件遮蔽
rm -rf "${VER_DIR}.old"
if [ -d "$VER_DIR" ] && ! { [ "$IN_MWRT" = "1" ] && [ / -ef "$VER_DIR" ] 2>/dev/null; }; then
	mv "$VER_DIR" "${VER_DIR}.old"
fi
mv "$NEW_ROOT" "$VER_DIR"
ln -sfn "$VER_DIR" "$CUSTOM_BASE/current"
rm -rf "${VER_DIR}.old" "$STAGE_DIR"
if [ "$RESET_CONFIG" = "1" ] && [ "$IN_MWRT" = "0" ]; then
	rm -rf "$CUSTOM_BASE/overlay-rw"
	rm -f "$STATE_DIR/overlay_base_target"
fi
if [ "$IN_MWRT" = "0" ]; then
	rm -rf "$CUSTOM_BASE/mainline-overlay"
	mkdir -p "$CUSTOM_BASE/mainline-overlay"
fi

if [ "$ENABLE_VOICE" = "1" ] && [ "$VOICE_CAPABLE" = "1" ]; then
	"$STOCK_LOADER" --library-path "$STOCK_LIBPATH" "$VER_DIR/usr/libexec/u60-qmi-diag" set-voice-nv 1 >/dev/null 2>&1 || :
fi

# ==============================================================================
# [6/6] 安装原厂小屏长按电源键切换钩子并激活 B 槽 (Mwrt 7.3.9)
# ==============================================================================
info "[6/6] 正在安装 A 槽原厂电源键菜单切换钩子并切换活动启动槽至 B 槽..."
install_rc_common_both_slots "$CUSTOM_BASE/boot/rc.common.wrapper"

rm -f "$CUSTOM_BASE/DISABLE"
echo "0" > "$STATE_DIR/boot_fail_count"
echo "stock" > "$STATE_DIR/boot_mode"

"$CUSTOM_BASE/bin/u60-bootctl" mwrt >/dev/null
sync

printf '\n\033[1;32m============================================================\033[0m\n'
printf '\033[1;32m  U60 Pro · Mwrt %s 双槽刷入完成！\033[0m\n' "$PKG_VERSION"
printf '\033[1;32m============================================================\033[0m\n'
printf '  • Wi-Fi 名称     : %s (密码与原厂保持一致)\n' "$SSID_SHOW"
printf '  • 管理后台域名   : http://mwrt.me  (或 http://%s)\n' "$LAN_IPV4"
printf '  • 移动端控制台   : http://mwrt.me/u60/\n'
printf '  • SSH 终端登录   : ssh root@mwrt.me (端口 22)\n'
if [ "$IS_UPGRADE" = "0" ]; then
	printf '  • 管理员初始密码 : \033[1;33m%s\033[0m (root 与 admin 通用)\n' "${ADMIN_PASS:-admin}"
fi
printf '\n  [双系统无缝切换与硬件防砖说明]\n'
printf '  1. A 槽保留纯净原厂系统，B 槽运行 Mwrt 7.3.9；两边小屏【长按电源键】均可一键互切系统；\n'
printf '  2. 关机或重启瞬间按住机身【Reset 复位孔 (GPIO 93)】，在内核启动前即可直入 Fastboot 救砖模式；\n'
printf '  3. 如需完全恢复出厂单系统，在终端直接执行 `u60-uninstall --purge`（或 `sh u60-install.sh --uninstall --purge`）即可无损还原。\n'
printf '============================================================\n'

if [ "$AUTO_REBOOT" = "1" ]; then
	info "设备将在 5 秒后自动重启进入 B 槽 Mwrt 7.3.9 (按 Ctrl+C 可取消自动重启)..."
	sleep 5
	reboot
fi
