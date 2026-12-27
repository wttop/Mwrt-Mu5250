#!/bin/sh
set -eu
dir=$(mktemp -d)
trap 'rm -f "$dir/lease" "$dir/resolv" "$dir/reload" "$dir/test.fn"; rmdir "$dir"' EXIT
file="$(dirname "$0")/../rootfs-overlay/usr/libexec/u60-5g-daemon.sh"
sed -n '/^restore_repeater_dns_if_empty() {/,/^}/p' "$file" |
	sed "s|/tmp/run/u60-repeater.json|$dir/lease|" > "$dir/test.fn"
. "$dir/test.fn"
RESOLV_AUTO=$dir/resolv
jsonfilter() { case "$4" in '@.active') echo "$active";; '@.dns') echo "$servers";; esac; }
ip() { [ "$1" = "$route" ] && echo "default dev wlan0"; }
killall() { echo "$*" >> "$dir/reload"; }
echo fixture > "$dir/lease"
active=false route=-4 servers='192.0.2.53 2001:db8::53'
restore_repeater_dns_if_empty
test ! -e "$RESOLV_AUTO"
active=true route=none
restore_repeater_dns_if_empty
test ! -e "$RESOLV_AUTO"
route=-4
echo 'nameserver 127.0.0.1' > "$RESOLV_AUTO"
restore_repeater_dns_if_empty
grep -qx 'nameserver 127.0.0.1' "$RESOLV_AUTO"
test ! -e "$dir/reload"
for route in -4 -6; do
	: > "$RESOLV_AUTO"
	restore_repeater_dns_if_empty
	grep -qx '# u60-repeater' "$RESOLV_AUTO"
	test "$(grep -c '^nameserver ' "$RESOLV_AUTO")" -eq 2
	restore_repeater_dns_if_empty
done
servers='bad;input'
: > "$RESOLV_AUTO"
restore_repeater_dns_if_empty
test ! -s "$RESOLV_AUTO"
test "$(wc -l < "$dir/reload")" -eq 2
echo 'repeater DNS tests passed'
