#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Exercise the actual launcher function in a child. Never launch a radio.
set -eu
file="${1:-rootfs-overlay/usr/libexec/u60-wifi-sta.sh}"
fn="$(sed -n '/^limit_sta_address_space() {$/,/^}$/p' "$file")"
[ -n "$fn" ]
before="$(ulimit -Sv)"
for limit in 262144 131072 65536; do
	# Changing the limit here affects only this test subprocess.
	(
		eval "$fn"
		ulimit -Sv "$limit"
		hard="$(ulimit -Hv)"
		limit_sta_address_space
		if [ "$limit" -gt 131072 ]; then limit=131072; fi
		[ "$(ulimit -Sv)" = "$limit" ]
		[ "$(ulimit -Hv)" = "$hard" ]
		exec sh -c 'test "$(ulimit -Sv)" = "$1"' sh "$limit"
	)
done
[ "$before" = "$(ulimit -Sv)" ]
echo "STA address space inheritance: ok"
