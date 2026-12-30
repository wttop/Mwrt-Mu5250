#!/bin/sh
# Keep one foreground DHCP client per associated STA, supervised by procd.
set -u

IFACE="${1:-wlan0}"
CONF="/var/run/hostapd-u60/wpa_supplicant-${IFACE}.conf"
WPA_CTRL="/var/run/wpa_supplicant/${IFACE}"
READY_STAMP="/tmp/run/u60-sta-launching.${IFACE}"
STATE_JSON="/tmp/run/u60-repeater.json"
HOOK=/usr/libexec/u60-udhcpc-sta.script
CARRIER="/sys/class/net/${IFACE}/carrier"
stopping=0
client=
trap 'stopping=1' INT TERM

is_sta_link_ready() {
	[ ! -f "$READY_STAMP" ] && [ -e "$WPA_CTRL" ] &&
		IFS= read -r carrier 2>/dev/null < "$CARRIER" && [ "$carrier" = 1 ]
}

clear_stale_lease() {
	if grep -q '"active":true' "$STATE_JSON" 2>/dev/null; then
		interface="$IFACE" "$HOOK" deconfig
	fi
}

stop_client() {
	[ -n "$client" ] || return 0
	kill -TERM "$client" 2>/dev/null || :
	# Wait for -R and any synchronous DHCP hooks before starting another
	# client. A signal to the supervisor can interrupt wait.
	while kill -0 "$client" 2>/dev/null; do
		wait "$client" 2>/dev/null || :
	done
	client=
	# A dead or unbound udhcpc may not have called deconfig.
	clear_stale_lease
}

# A long-lived lease can outlast the association by hours. Monitor carrier
# even after bound; leave the supplicant running so it can reconnect.
if ! is_sta_link_ready; then
	clear_stale_lease
fi
lost=0
while [ "$stopping" = 0 ] && [ -f "$CONF" ]; do
	if [ -n "$client" ] && ! kill -0 "$client" 2>/dev/null; then
		wait "$client" 2>/dev/null || :
		clear_stale_lease
		exit 1  # procd owns the restart delay
	fi
	if is_sta_link_ready; then
		lost=0
		if [ -z "$client" ]; then
			/sbin/udhcpc -f -i "$IFACE" -s "$HOOK" -R -t 5 -T 3 -A 8 &
			client=$!
		fi
	elif [ -n "$client" ]; then
		# Ignore brief carrier flicker during roaming.
		lost=$((lost + 1))
		if [ "$lost" -ge 3 ]; then
			stop_client
		fi
	fi
	sleep 1
done
stop_client
