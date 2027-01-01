#!/bin/sh
# Wi-Fi Repeater (WISP / STA) wpa_supplicant launcher for WCN7851 (wlan0)
set -u

IFACE="${1:-wlan0}"
CONF="/var/run/hostapd-u60/wpa_supplicant-${IFACE}.conf"
READY_STAMP="/tmp/run/u60-sta-launching.${IFACE}"
mkdir -p /var/run/wpa_supplicant /tmp/run

[ -f "$CONF" ] || exit 0
: > "$READY_STAMP" 2>/dev/null || :
rm -f "/var/run/wpa_supplicant/${IFACE}"

attempt=0
while [ ! -d "/sys/class/net/$IFACE" ]; do
	attempt=$((attempt + 1))
	if [ "$attempt" -ge 30 ]; then
		rm -f "$READY_STAMP" 2>/dev/null || :
		exit 1
	fi
	sleep 1
done

ip link set dev "$IFACE" down 2>/dev/null || :
ip link set dev "$IFACE" nomaster 2>/dev/null || :
if [ "$IFACE" = "wlan0" ]; then
	_m2="$(sed -n "/config wifi-iface 'main_2g'/,/^config /s/.*option macaddr '\([^']*\)'.*/\1/p" /proc/1/root/etc/config/wireless /etc/config/wireless 2>/dev/null | head -n 1 | tr 'A-F' 'a-f')"
	if [ -z "$_m2" ]; then
		_phy="$(ls /sys/class/ieee80211 2>/dev/null | head -n 1 || echo phy0)"
		_phy_mac="$(tr 'A-F' 'a-f' < "/sys/class/ieee80211/${_phy}/macaddress" 2>/dev/null | tr -d ' \t\r\n' || :)"
		case "$_phy_mac" in
			00:00:00:00:00:00|"") ;;
			[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f])
				_m2="$_phy_mac"
				;;
		esac
	fi
	[ -n "$_m2" ] || _m2="02:52:50:00:01:fe"
	ip link set dev "$IFACE" address "$_m2" 2>/dev/null || :
fi
ip -4 addr flush dev "$IFACE" 2>/dev/null || :
ip -6 addr flush dev "$IFACE" scope global 2>/dev/null || :
ip -6 route flush dev "$IFACE" 2>/dev/null || :
iw dev "$IFACE" set type managed 2>/dev/null || :
# Accept upstream IPv6 Router Advertisements (SLAAC + default route) on STA wlan0 even when forwarding=1
sysctl -qw "net.ipv6.conf.${IFACE}.disable_ipv6=0" \
           "net.ipv6.conf.${IFACE}.accept_ra=2" \
           "net.ipv6.conf.${IFACE}.accept_ra_defrtr=1" \
           "net.ipv6.conf.${IFACE}.accept_ra_pinfo=1" 2>/dev/null || :
sleep 1
ip link set dev "$IFACE" up 2>/dev/null || :

rm -f "/var/run/wpa_supplicant/${IFACE}" "$READY_STAMP"
# Bound the STA supplicant only. Both loader paths below replace this shell.
# BusyBox ash uses KiB for -v. Keep tighter inherited limits and the hard limit.
limit_sta_address_space() {
	local current cap=131072
	current="$(ulimit -Sv 2>/dev/null)" || return 1
	case "$current" in
		unlimited) ;;
		''|*[!0-9]*) return 1 ;;
		*) [ "$current" -gt "$cap" ] || return 0 ;;
	esac
	ulimit -Sv "$cap"
}

limit_sta_address_space || logger -t u60-wifi-sta "Cannot limit supplicant address space"
if [ -x /proc/1/root/usr/sbin/wpa_supplicant ] && [ -x /proc/1/root/lib/ld-musl-aarch64.so.1 ]; then
	exec /proc/1/root/lib/ld-musl-aarch64.so.1 --library-path /proc/1/root/usr/lib:/proc/1/root/lib /proc/1/root/usr/sbin/wpa_supplicant -D nl80211 -i "$IFACE" -c "$CONF"
fi
exec /usr/sbin/wpa_supplicant -D nl80211 -i "$IFACE" -c "$CONF"
