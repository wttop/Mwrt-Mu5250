#!/bin/sh
# Unified Single-Process Multi-Interface Wi-Fi 7 (2.4G / 5G / 6G 320MHz EHT + MLO) hostapd launcher
# Passing wlan0.conf + wlan2.conf to ONE hostapd instance enables IEEE 802.11ax/be Co-Located RNR
# (Reduced Neighbor Report, Element 201) so 2.4G/5G beacons advertise 6 GHz AP out-of-band!
set -u

mkdir -p /var/run/hostapd

CONFS=""
NEED_WLAN2=0
MLO_MODE=0
if [ -f /var/run/hostapd-u60/wlan2-link0.conf ] && [ -f /var/run/hostapd-u60/wlan2-link1.conf ]; then
	MLO_MODE=1
	NEED_WLAN2=1
	CONFS="/var/run/hostapd-u60/wlan2-link0.conf /var/run/hostapd-u60/wlan2-link1.conf"
else
	if [ -f /var/run/hostapd-u60/wlan2.conf ]; then
		NEED_WLAN2=1
		CONFS="/var/run/hostapd-u60/wlan2.conf"
	fi
	if [ -f /var/run/hostapd-u60/wlan0.conf ]; then
		CONFS="$CONFS /var/run/hostapd-u60/wlan0.conf"
	fi
fi

[ -n "$CONFS" ] || exit 0

# Ensure no lingering hostapd / .u60-hostapd-raw instance holds nl80211 frame matches
for _c in /proc/[0-9]*/cmdline; do
	[ -r "$_c" ] || continue
	_p="${_c%/cmdline}"
	_pid="${_p#/proc/}"
	[ "$_pid" != "$$" ] && [ "$_pid" != "${PPID:-0}" ] || continue
	_comm="$(cat "$_p/comm" 2>/dev/null || :)"
	case "$_comm" in
		hostapd|wpad|.u60-hostapd*|ld-musl-aarch64)
			if grep -qaE "/var/run/hostapd-u60/|/tmp/\.u60-hostapd" "$_c" 2>/dev/null; then
				kill "$_pid" 2>/dev/null || :
			fi
			;;
	esac
done

if [ ! -d /sys/module/wlan ]; then
	for _cf in /var/run/hostapd-u60/wlan0.conf /var/run/hostapd-u60/wlan2.conf /var/run/hostapd-u60/wlan2-link0.conf /var/run/hostapd-u60/wlan2-link1.conf; do
		[ -f "$_cf" ] && sed -i '/^ht2040_coex_disable=/d' "$_cf" 2>/dev/null || :
	done
fi

attempt=0
while [ ! -d /sys/class/net/wlan0 ] || [ ! -d /sys/class/net/br-lan ]; do
	attempt=$((attempt + 1))
	[ "$attempt" -lt 30 ] || exit 1
	sleep 1
done

PHY="$(ls /sys/class/ieee80211 2>/dev/null | head -n 1 || echo phy0)"
CC="$(uci -q get u60_wifi.global.country_code 2>/dev/null || echo US)"
if [ "$NEED_WLAN2" = "1" ] && grep -q '^op_class=13' /var/run/hostapd-u60/wlan2.conf /var/run/hostapd-u60/wlan2-link0.conf /var/run/hostapd-u60/wlan2-link1.conf 2>/dev/null; then
	case "$CC" in ""|CN|00) CC="US" ;; esac
fi
if [ -n "$CC" ]; then
	_reg_now="$(iw reg get 2>/dev/null || :)"
	_g_cc="$(printf '%s\n' "$_reg_now" | awk '/^global/{g=1; next} g && /^country /{sub(/:.*/,"",$2); print $2; exit}')"
	_p_cc="$(printf '%s\n' "$_reg_now" | awk '/^phy#/{p=1; next} p && /^country /{sub(/:.*/,"",$2); print $2; exit}')"
	if [ "$_g_cc" != "$CC" ] || { [ -n "$_p_cc" ] && [ "$_p_cc" != "$CC" ]; }; then
		iw reg set "$CC" 2>/dev/null || :
	fi
fi
# Ensure WCN7851 self-managed phy#0 regulatory domain matches CC before hostapd opens 6 GHz channels
if [ -d /sys/module/wlan ] && [ -n "$CC" ] && [ -x /usr/sbin/u60-ipa-ctl ] && [ -d /sys/class/net/wlan0 ]; then
	PHY_CC="$(iw reg get 2>/dev/null | awk '/^phy#/{p=1; next} p && /^country /{sub(/:.*/,"",$2); print $2; exit}')"
	if [ "$PHY_CC" != "$CC" ] && [ ! -f /var/run/hostapd-u60/wpa_supplicant-wlan0.conf ]; then
		ip link set dev wlan0 down 2>/dev/null || :
		ip link set dev wlan0 nomaster 2>/dev/null || :
		iw dev wlan0 set type managed 2>/dev/null || :
		ip link set dev wlan0 up 2>/dev/null || :
		/usr/sbin/u60-ipa-ctl country wlan0 "$CC" >/dev/null 2>&1 || :
		sleep 1
		ip link set dev wlan0 down 2>/dev/null || :
		iw dev wlan0 set type __ap 2>/dev/null || :
	fi
fi
_m2="$(sed -n "/config wifi-iface 'main_2g'/,/^config /s/.*option macaddr '\([^']*\)'.*/\1/p" /proc/1/root/etc/config/wireless 2>/dev/null | head -n 1 | tr 'A-F' 'a-f')"
_m5="$(sed -n "/config wifi-iface 'main_5g'/,/^config /s/.*option macaddr '\([^']*\)'.*/\1/p" /proc/1/root/etc/config/wireless 2>/dev/null | head -n 1 | tr 'A-F' 'a-f')"
if [ -z "$_m2" ] || [ -z "$_m5" ]; then
	_phy_mac="$(tr 'A-F' 'a-f' < "/sys/class/ieee80211/${PHY}/macaddress" 2>/dev/null | tr -d ' \t\r\n' || :)"
	case "$_phy_mac" in
		00:00:00:00:00:00|"") ;;
		[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f])
			[ -n "$_m2" ] || _m2="$_phy_mac"
			if [ -z "$_m5" ]; then
				_b4="${_phy_mac#??:??:??:}"
				_b4="${_b4%%:*}"
				_b4v=$(( (0x$_b4 ^ 0x08) & 0xff ))
				_m5="$(printf '%s:%02x:%s' "${_phy_mac%%:??:??:??}" "$_b4v" "${_phy_mac#??:??:??:??:}")"
			fi
			;;
	esac
fi
[ -n "$_m2" ] || _m2="02:52:50:00:01:fe"
[ -n "$_m5" ] || _m5="02:52:50:00:02:fe"

if [ "$NEED_WLAN2" = "1" ] && [ ! -d /sys/class/net/wlan2 ]; then
	iw phy "$PHY" interface add wlan2 type __ap 2>/dev/null || :
fi

rm -f /var/run/hostapd/wlan2* /var/run/hostapd/wlan0* 2>/dev/null || :
if [ "$MLO_MODE" = "1" ]; then
	if [ -d /sys/class/net/wlan0 ]; then
		ip link set dev wlan0 down 2>/dev/null || :
		ip link set dev wlan0 nomaster 2>/dev/null || :
		ip link set dev wlan0 address "02:52:50:00:00:fe" 2>/dev/null || :
	fi
	if [ -d /sys/class/net/wlan2 ]; then
		ip link set dev wlan2 down 2>/dev/null || :
		ip link set dev wlan2 nomaster 2>/dev/null || :
		ip link set dev wlan2 address "$_m5" 2>/dev/null || :
		iw dev wlan2 set type __ap 2>/dev/null || :
	fi
else
	if [ -d /sys/class/net/wlan0 ] && [ ! -f /var/run/hostapd-u60/wpa_supplicant-wlan0.conf ]; then
		ip link set dev wlan0 down 2>/dev/null || :
		ip link set dev wlan0 address "$_m2" 2>/dev/null || :
	fi
	if [ -d /sys/class/net/wlan2 ]; then
		ip link set dev wlan2 down 2>/dev/null || :
		ip link set dev wlan2 address "$_m5" 2>/dev/null || :
	fi
	for IFACE in wlan2 wlan0; do
		if [ -f "/var/run/hostapd-u60/${IFACE}.conf" ] && [ -d "/sys/class/net/${IFACE}" ]; then
			ip link set dev "$IFACE" down 2>/dev/null || :
			ip link set dev "$IFACE" nomaster 2>/dev/null || :
			iw dev "$IFACE" set type __ap 2>/dev/null || :
		elif [ -d "/sys/class/net/${IFACE}" ]; then
			if [ "$IFACE" != "wlan0" ] || [ ! -f "/var/run/hostapd-u60/wpa_supplicant-wlan0.conf" ]; then
				ip link set dev "$IFACE" down 2>/dev/null || :
				ip link set dev "$IFACE" nomaster 2>/dev/null || :
			fi
		fi
	done
fi

if [ -f /var/run/hostapd-u60/wpa_supplicant-wlan0.conf ]; then
	# WCN7851 WISP STA+SAP mode: let wlan0 STA associate first so qcacld-3.0 never deadlocks
	# trying to CSA an already-beaconing SAP, then align 5 GHz wlan2 SAP onto STA's exact channel (SCC).
	w_try=0
	while [ "$w_try" -lt 7 ]; do
		if iw dev wlan0 link 2>/dev/null | grep -q "Connected to "; then
			break
		fi
		w_try=$((w_try + 1))
		sleep 1
	done
	if [ -f /var/run/hostapd-u60/wlan2.conf ] && grep -q '^hw_mode=a$' /var/run/hostapd-u60/wlan2.conf && ! grep -q '^op_class=13' /var/run/hostapd-u60/wlan2.conf; then
		STA_FREQ="$(iw dev wlan0 link 2>/dev/null | awk '/freq:/ {print int($2); exit}')"
		if [ -n "$STA_FREQ" ] && { { [ "$STA_FREQ" -ge 5180 ] && [ "$STA_FREQ" -le 5240 ]; } || { [ "$STA_FREQ" -ge 5745 ] && [ "$STA_FREQ" -le 5805 ]; }; }; then
			STA_CH=$(( (STA_FREQ - 5000) / 5 ))
			if [ "$STA_CH" -le 48 ]; then
				STA_SEG0=42
				PLUS=$(( ((STA_CH - 36) / 4) % 2 ))
			else
				STA_SEG0=155
				PLUS=$(( ((STA_CH - 149) / 4) % 2 ))
			fi
			if [ "$PLUS" -eq 0 ]; then
				HT_CAP='[HT40+][HT40-][SHORT-GI-20][SHORT-GI-40]'
			else
				HT_CAP='[HT40-][HT40+][SHORT-GI-20][SHORT-GI-40]'
			fi
			sed -i \
				-e "s/^channel=.*/channel=${STA_CH}/" \
				-e "s/^ht_capab=.*/ht_capab=${HT_CAP}/" \
				-e "s/^vht_oper_chwidth=.*/vht_oper_chwidth=1/" \
				-e "s/^he_oper_chwidth=.*/he_oper_chwidth=1/" \
				-e "s/^eht_oper_chwidth=.*/eht_oper_chwidth=1/" \
				-e "s/^vht_oper_centr_freq_seg0_idx=.*/vht_oper_centr_freq_seg0_idx=${STA_SEG0}/" \
				-e "s/^he_oper_centr_freq_seg0_idx=.*/he_oper_centr_freq_seg0_idx=${STA_SEG0}/" \
				-e "s/^eht_oper_centr_freq_seg0_idx=.*/eht_oper_centr_freq_seg0_idx=${STA_SEG0}/" \
				/var/run/hostapd-u60/wlan2.conf 2>/dev/null || :
		fi
	fi
else
	sleep 2
fi

apply_post_up_txpower_bg() {
	(
		HCLI="/usr/sbin/hostapd_cli"
		if [ -x /proc/1/root/usr/sbin/hostapd_cli ] && [ -x /proc/1/root/lib/ld-musl-aarch64.so.1 ]; then
			HCLI="/proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib /proc/1/root/usr/sbin/hostapd_cli"
		fi
		if [ "$MLO_MODE" = "1" ]; then
			(
				_txp=30
				if command -v jsonfilter >/dev/null 2>&1; then
					_m0="$(jsonfilter -i /var/run/hostapd-u60/wlan2-link0.meta -e '@.txpower' 2>/dev/null || :)"
					_m1="$(jsonfilter -i /var/run/hostapd-u60/wlan2-link1.meta -e '@.txpower' 2>/dev/null || :)"
					_max=0
					case "$_m0" in ''|*[!0-9]*) ;; *) [ "$_m0" -ge 8 ] && [ "$_m0" -le 30 ] && [ "$_m0" -gt "$_max" ] && _max="$_m0" ;; esac
					case "$_m1" in ''|*[!0-9]*) ;; *) [ "$_m1" -ge 8 ] && [ "$_m1" -le 30 ] && [ "$_m1" -gt "$_max" ] && _max="$_m1" ;; esac
					[ "$_max" -gt 0 ] && _txp="$_max"
				fi
				_mbm=$((_txp * 100))
				_t=0
				_up1_done=0
				while [ "$_t" -lt 95 ]; do
					if [ -e /var/run/hostapd/wlan2_link0 ] || [ -e /var/run/hostapd/wlan2_link1 ]; then
						# shellcheck disable=SC2086
						_st0="$($HCLI -p /var/run/hostapd -i wlan2_link0 status 2>/dev/null || :)"
						# shellcheck disable=SC2086
						_st1="$($HCLI -p /var/run/hostapd -i wlan2_link1 status 2>/dev/null || :)"
						_l0_en=0
						_l1_en=0
						case "$_st0" in *"state=ENABLED"*) _l0_en=1 ;; esac
						case "$_st1" in *"state=ENABLED"*) _l1_en=1 ;; esac
						if [ "$_up1_done" = "0" ] && { [ "$_l0_en" = "1" ] || [ "$_l1_en" = "1" ]; }; then
							_up1_done=1
							sleep 1
							ip link set dev wlan2 master br-lan 2>/dev/null || :
							iw dev wlan2 set txpower fixed "$_mbm" 2>/dev/null || \
								iw dev wlan2 set txpower limit "$_mbm" 2>/dev/null || :
							if [ "$_l0_en" = "1" ] && [ "$_l1_en" = "1" ]; then
								# shellcheck disable=SC2086
								$HCLI -p /var/run/hostapd -i wlan2_link0 update_beacon >/dev/null 2>&1 || :
								# shellcheck disable=SC2086
								$HCLI -p /var/run/hostapd -i wlan2_link1 update_beacon >/dev/null 2>&1 || :
								rm -f /tmp/u60-wifi-status.json 2>/dev/null || :
								exit 0
							fi
							rm -f /tmp/u60-wifi-status.json 2>/dev/null || :
						elif [ "$_up1_done" = "1" ] && [ "$_l0_en" = "1" ] && [ "$_l1_en" = "1" ]; then
							sleep 1
							ip link set dev wlan2 master br-lan 2>/dev/null || :
							iw dev wlan2 set txpower fixed "$_mbm" 2>/dev/null || \
								iw dev wlan2 set txpower limit "$_mbm" 2>/dev/null || :
							# Refresh both links' beacon templates so 2.4G advertises 5G 160MHz
							# RNR + Basic Multi-Link partner info immediately upon DFS CAC completion.
							# shellcheck disable=SC2086
							$HCLI -p /var/run/hostapd -i wlan2_link0 update_beacon >/dev/null 2>&1 || :
							# shellcheck disable=SC2086
							$HCLI -p /var/run/hostapd -i wlan2_link1 update_beacon >/dev/null 2>&1 || :
							rm -f /tmp/u60-wifi-status.json 2>/dev/null || :
							# Let updated 5G beacons and 2.4G RNR/MLD partner IEs broadcast for ~30
							# beacon intervals before steering single-link 2.4G Wi-Fi 7 ([EHT]) clients.
							sleep 3
							_2g_if=""
							_hi_if=""
							case "$_st0" in *"freq=24"*) _2g_if="wlan2_link0"; _hi_if="wlan2_link1" ;; esac
							case "$_st1" in *"freq=24"*) _2g_if="wlan2_link1"; _hi_if="wlan2_link0" ;; esac
							if [ -n "$_2g_if" ] && [ -n "$_hi_if" ]; then
								# shellcheck disable=SC2086
								_2g_stas="$($HCLI -p /var/run/hostapd -i "$_2g_if" list_sta 2>/dev/null || :)"
								# shellcheck disable=SC2086
								_hi_stas=" $($HCLI -p /var/run/hostapd -i "$_hi_if" list_sta 2>/dev/null | tr '\n' ' ') "
								_pmk_flushed=0
								for _smac in $_2g_stas; do
									case "$_hi_stas" in
										*" $_smac "*) continue ;;
									esac
									# shellcheck disable=SC2086
									_sinfo="$($HCLI -p /var/run/hostapd -i "$_2g_if" sta "$_smac" 2>/dev/null || :)"
									case "$_sinfo" in
										*"[EHT]"*)
											if [ "$_pmk_flushed" = "0" ]; then
												_pmk_flushed=1
												# Flush non-MLO single-link PMKSA entries cached during CAC so
												# clients perform a fresh dual-link MLO SAE association.
												# shellcheck disable=SC2086
												$HCLI -p /var/run/hostapd -i wlan2_link0 pmksa_flush >/dev/null 2>&1 || :
												# shellcheck disable=SC2086
												$HCLI -p /var/run/hostapd -i wlan2_link1 pmksa_flush >/dev/null 2>&1 || :
											fi
											logger -t u60-wifi "Post-CAC MLO upgrade: steering Wi-Fi 7 STA $_smac from $_2g_if to dual-link MLO"
											# shellcheck disable=SC2086
											$HCLI -p /var/run/hostapd -i "$_2g_if" deauthenticate "$_smac" reason=3 >/dev/null 2>&1 || :
											;;
									esac
								done
								if [ "$_pmk_flushed" = "1" ]; then
									sleep 2
									rm -f /tmp/u60-wifi-status.json 2>/dev/null || :
								fi
							fi
							exit 0
						fi
					fi
					_t=$((_t + 1))
					sleep 1
				done
			) </dev/null >/dev/null 2>&1 &
		else
			for _ifn in wlan0 wlan2; do
				[ -f "/var/run/hostapd-u60/${_ifn}.conf" ] || continue
				(
					_txp=30
					if [ -s "/var/run/hostapd-u60/${_ifn}.meta" ] && command -v jsonfilter >/dev/null 2>&1; then
						_mt="$(jsonfilter -i "/var/run/hostapd-u60/${_ifn}.meta" -e '@.txpower' 2>/dev/null || :)"
						case "$_mt" in ''|*[!0-9]*) ;; *) [ "$_mt" -ge 8 ] && [ "$_mt" -le 30 ] && _txp="$_mt" ;; esac
					fi
					_mbm=$((_txp * 100))
					_t=0
					while [ "$_t" -lt 75 ]; do
						if [ -e "/var/run/hostapd/${_ifn}" ]; then
							# shellcheck disable=SC2086
							_st="$($HCLI -p /var/run/hostapd -i "$_ifn" status 2>/dev/null || :)"
							case "$_st" in
								*"state=ENABLED"*)
									sleep 1
									ip link set dev "$_ifn" master br-lan 2>/dev/null || :
									iw dev "$_ifn" set txpower fixed "$_mbm" 2>/dev/null || \
										iw dev "$_ifn" set txpower limit "$_mbm" 2>/dev/null || :
									rm -f /tmp/u60-wifi-status.json 2>/dev/null || :
									exit 0
									;;
							esac
						fi
						_t=$((_t + 1))
						sleep 1
					done
				) </dev/null >/dev/null 2>&1 &
			done
		fi
	) </dev/null >/dev/null 2>&1 &
}

apply_post_up_txpower_bg

HAPD_BIN="/usr/sbin/hostapd"
HAPD_LD=""

prepare_patched_hostapd() {
	_src="/usr/sbin/hostapd"
	if [ -x /proc/1/root/usr/sbin/hostapd ] && [ -x /proc/1/root/lib/ld-musl-aarch64.so.1 ]; then
		_src="/proc/1/root/usr/sbin/hostapd"
		HAPD_LD="/proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib"
	fi
	HAPD_BIN="$_src"

	command -v ucode >/dev/null 2>&1 || return 0
	if [ -x /tmp/.u60-wpad-mlo/hostapd ] && [ -x /tmp/.u60-wpad-mlo/wpad ]; then
		HAPD_BIN="/tmp/.u60-wpad-mlo/hostapd"
		return 0
	fi

	rm -rf /tmp/.u60-wpad-mlo.tmp 2>/dev/null || :
	mkdir -p /tmp/.u60-wpad-mlo.tmp || return 0
	cp -fL "$_src" /tmp/.u60-wpad-mlo.tmp/wpad || {
		rm -rf /tmp/.u60-wpad-mlo.tmp 2>/dev/null || :
		return 0
	}

	# Patch 5 upstream hostapd v2.12-devel (OpenWrt 25.12.6 wpad) MLO bugs in RAM:
	# 1) wpa_auth_sta_deinit() NULL sm->wpa_auth guard against partner-link UAF
	# 2) handle_auth() MLD-aware wpa_sm ownership check + ap_sta_clear_other_link_wpa_sm()
	#    BEFORE memset(&sta->mld_info, 0, sizeof(sta->mld_info)) wipes mld_sta, plus
	#    immediate purge of stale partner-link sta_info entries across all MLD links
	# 3) hostapd_process_assoc_ml_info() purge stale partner-link sta_info instead of
	#    rejecting the partner link with "MLD: link: Station already exists" after Disassoc
	# 4) hostapd_process_assoc_ml_info() guard against self-freeing assoc_sta->wpa_sm
	#    when link_sta->wpa_sm already borrows assoc_sta->wpa_sm on duplicate Assoc Req
	# 5) handle_assoc_cb(ok=0) clear sta->added_unassoc after hostapd_drv_sta_remove()
	if ucode -e '
		import * as fs from "fs";
		let f = fs.open("/tmp/.u60-wpad-mlo.tmp/wpad", "r+");
		if (!f) exit(1);
		function chk(off, hex_exp) {
			f.seek(off, 0);
			let b = f.read(length(hex_exp) / 2);
			return (b != null && hexenc(b) == lc(hex_exp));
		}
		function wr(off, hex_val) {
			f.seek(off, 0);
			let raw = hexdec(hex_val);
			if (f.write(raw) != length(raw)) exit(2);
		}
		let zero452 = replace(sprintf("%452s", ""), " ", "00");
		if (!chk(0xd0, "70241c000000000070241c0000000000") ||
		    !chk(0x2e74c, "000a00b4fd7bbda9") ||
		    !chk(0xadcd8, "60c20f915600fe97") ||
		    !chk(0xadcf8, "603640b901848052") ||
		    !chk(0xb073c, "f60300aa200100b4210600d0") ||
		    !chk(0xb0f04, "60e640f911f6fd97e0e640f960e600f9") ||
		    !chk(0xb6f88, "4ab0fd97") ||
		    !chk(0xb732c, "61affd97") ||
		    !chk(0x1c2470, zero452)) {
			f.close();
			exit(3);
		}
		wr(0xd0, "34261c000000000034261c0000000000");
		wr(0x2e74c, "494f0614");
		wr(0xadcd8, "eb510414");
		wr(0xadcf8, "0c000014");
		wr(0xb0744, "ac470414");
		wr(0xb0f04, "a94504141f2003d51f2003d51f2003d5");
		wr(0xb6f88, "912d0414");
		wr(0xb732c, "ad2c0414");
		wr(0x1c2470,
		   "800000b4100040f9500000b4b5b0f917c0035fd6" +
		   "7f7201b980f3fff000202291e10314aae20313aa0df2f997" +
		   "603640b9018480520000010a1f00016b4002005460e640f9000200b4800a40f9e10313aa905ffe97" +
		   "c00000368006409101604139608257393f00006bc100005460e640f99bb0f997e10313aae00314aa" +
		   "dca8f9977fe600f9800a40f9400500b40088663900050034802248f9c00400b4f55bbea9f76301a9" +
		   "f6088292151440f9b502168b802248f9a10216cb00a000913f0000eb400300549f0215eba0020054" +
		   "61420091e00315aaa4a8f997200200b4f70300aae0e640f9a00000b461e640f91f0001eb40000054" +
		   "7ab0f997ffe600f920008052e0c20f398006409100604139e0821739e00315aae10317aa00cbf997" +
		   "b52648f9b502168be3ffff17f76341a9f55bc2a860c20f91ceadfb17" +
		   "60e640f9e1e640f9a00000b41f0001eb8000005464b0f997e1e640f961e600f953bafb17" +
		   "b982f99760b245390078191260b205396cd2fb17" +
		   "b482f997c0b2453900781912c0b2053950d3fb17" +
		   "c0e640f9a00000b4e1e640f91f0001eb4000005451b0f997dfe600f920008052c0c20f39e0825739" +
		   "c0821739e00315aae10316aad8caf997160080d24db8fb17");
		f.close();
	' >/dev/null 2>&1; then
		chmod 0755 /tmp/.u60-wpad-mlo.tmp/wpad
		ln -sf wpad /tmp/.u60-wpad-mlo.tmp/hostapd
		rm -rf /tmp/.u60-wpad-mlo 2>/dev/null || :
		mv /tmp/.u60-wpad-mlo.tmp /tmp/.u60-wpad-mlo
		HAPD_BIN="/tmp/.u60-wpad-mlo/hostapd"
	else
		rm -rf /tmp/.u60-wpad-mlo.tmp 2>/dev/null || :
	fi
}

prepare_patched_hostapd

run_hapd() {
	if [ ! -d /sys/module/wlan ] && [ -x /sbin/fw4 ]; then
		(
			for _t in 1 2 3 4 5 6 7 8 9 10; do
				sleep 1
				if [ -d /sys/class/net/br-lan/lower_wlan2 ] || [ -d /sys/class/net/br-lan/lower_wlan0 ]; then
					/sbin/fw4 reload >/dev/null 2>&1 || :
					break
				fi
			done
		) </dev/null >/dev/null 2>&1 &
	fi
	if [ -n "$HAPD_LD" ]; then
		# shellcheck disable=SC2086
		$HAPD_LD "$HAPD_BIN" "$@"
		return $?
	fi
	"$HAPD_BIN" "$@"
}

if [ "$MLO_MODE" = "1" ]; then
	_t0="$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)"
	# shellcheck disable=SC2086
	run_hapd $CONFS
	rc=$?
	_t1="$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)"
	if [ "$rc" -ne 0 ]; then
		if [ $((_t1 - _t0)) -ge 8 ]; then
			logger -t u60-wifi "Warning: MLO dual-link hostapd exited ($rc) after $((_t1 - _t0))s; respawning MLO via procd"
			rm -f /var/run/hostapd/wlan2* /var/run/hostapd/wlan0* 2>/dev/null || :
			exit "$rc"
		fi
		logger -t u60-wifi "Warning: MLO dual-link hostapd failed at startup ($rc); keeping single-band AP online as failsafe"
		rm -f /var/run/hostapd/wlan2* /var/run/hostapd/wlan0* 2>/dev/null || :
		sed -e '/^mld_ap=/d' -e '/^mld_addr=/d' -e '/^bssid=/d' /var/run/hostapd-u60/wlan2-link0.conf > /tmp/wlan2-mlo-fallback.conf
		run_hapd /tmp/wlan2-mlo-fallback.conf
		exit $?
	fi
	exit 0
fi

if [ "$NEED_WLAN2" = "1" ] && [ -f /var/run/hostapd-u60/wlan0.conf ]; then
	# shellcheck disable=SC2086
	run_hapd $CONFS
	rc=$?
	if [ "$rc" -ne 0 ]; then
		logger -t u60-wifi "Warning: dual-AP hostapd exited ($rc); keeping wlan0 AP online as failsafe"
		rm -f /var/run/hostapd/wlan2 /var/run/hostapd/wlan0 2>/dev/null || :
		[ -d /sys/class/net/wlan2 ] && ip link set dev wlan2 down 2>/dev/null || :
		if [ -n "$HAPD_LD" ]; then
			# shellcheck disable=SC2086
			exec $HAPD_LD "$HAPD_BIN" /var/run/hostapd-u60/wlan0.conf
		fi
		exec "$HAPD_BIN" /var/run/hostapd-u60/wlan0.conf
	fi
	exit 0
fi

if [ -n "$HAPD_LD" ]; then
	# shellcheck disable=SC2086
	exec $HAPD_LD "$HAPD_BIN" $CONFS
fi
# shellcheck disable=SC2086
exec "$HAPD_BIN" $CONFS
