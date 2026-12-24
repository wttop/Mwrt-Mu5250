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
[ -n "$CC" ] && iw reg set "$CC" 2>/dev/null || :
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
				while [ "$_t" -lt 75 ]; do
					if [ -e /var/run/hostapd/wlan2_link0 ] || [ -e /var/run/hostapd/wlan2_link1 ]; then
						# shellcheck disable=SC2086
						_st0="$($HCLI -p /var/run/hostapd -i wlan2_link0 status 2>/dev/null || :)"
						# shellcheck disable=SC2086
						_st1="$($HCLI -p /var/run/hostapd -i wlan2_link1 status 2>/dev/null || :)"
						case "$_st0 $_st1" in
							*"state=ENABLED"*)
								sleep 1
								ip link set dev wlan2 master br-lan 2>/dev/null || :
								iw dev wlan2 set txpower fixed "$_mbm" 2>/dev/null || \
									iw dev wlan2 set txpower limit "$_mbm" 2>/dev/null || :
								rm -f /tmp/u60-wifi-status.json 2>/dev/null || :
								exit 0
								;;
						esac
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
	if [ -x /proc/1/root/usr/sbin/hostapd ] && [ -x /proc/1/root/lib/ld-musl-aarch64.so.1 ]; then
		# shellcheck disable=SC2086
		/proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib /proc/1/root/usr/sbin/hostapd "$@"
		return $?
	fi
	# shellcheck disable=SC2086
	/usr/sbin/hostapd "$@"
}

if [ "$MLO_MODE" = "1" ]; then
	# shellcheck disable=SC2086
	run_hapd $CONFS
	rc=$?
	if [ "$rc" -ne 0 ]; then
		logger -t u60-wifi "Warning: MLO dual-link hostapd exited ($rc); keeping single-band AP online as failsafe"
		rm -f /var/run/hostapd/wlan2* /var/run/hostapd/wlan0* 2>/dev/null || :
		sed -e '/^mld_ap=/d' -e '/^mld_addr=/d' -e '/^bssid=/d' /var/run/hostapd-u60/wlan2-link0.conf > /tmp/wlan2-mlo-fallback.conf
		exec /usr/sbin/hostapd /tmp/wlan2-mlo-fallback.conf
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
		exec /bin/sh -c '
			if [ -x /proc/1/root/usr/sbin/hostapd ] && [ -x /proc/1/root/lib/ld-musl-aarch64.so.1 ]; then
				exec /proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib /proc/1/root/usr/sbin/hostapd /var/run/hostapd-u60/wlan0.conf
			fi
			exec /usr/sbin/hostapd /var/run/hostapd-u60/wlan0.conf
		'
	fi
	exit 0
fi

if [ -x /proc/1/root/usr/sbin/hostapd ] && [ -x /proc/1/root/lib/ld-musl-aarch64.so.1 ]; then
	# shellcheck disable=SC2086
	exec /proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib /proc/1/root/usr/sbin/hostapd $CONFS
fi
# shellcheck disable=SC2086
exec /usr/sbin/hostapd $CONFS
