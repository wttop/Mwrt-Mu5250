#!/bin/sh
set -eu

dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT

daemon_file="$(dirname "$0")/../rootfs-overlay/usr/libexec/u60-5g-daemon.sh"
PFX_HIST_FILE="$dir/lan-pfx64.history"
DEPRECATED_PFX_LFT=1800
U60_DEPRECATED_PROTO=242
ACT_FILE="$dir/u60-active-pfx64"
ADDRS_FILE="$dir/addrs"
ROUTES_FILE="$dir/routes"
LOG_FILE="$dir/ops.log"

awk '/^record_lan_pfx64_history\(\) \{/,/^run_qmi_diag\(\) \{/ { if ($0 !~ /^run_qmi_diag\(\)/) print }' "$daemon_file" | \
	sed -e "s|/tmp/run/u60-active-pfx64|$ACT_FILE|g" \
	    -e "s|/usr/libexec/u60-ipv6-lan-prefix|mock_lan_prefix|g" > "$dir/funcs.sh"
# shellcheck disable=SC1090
. "$dir/funcs.sh"

: > "$ADDRS_FILE"
: > "$ROUTES_FILE"
: > "$LOG_FILE"

mock_lan_prefix() {
	case "$1" in
		2409:890e:858:711:*) echo "2409:890e:858:711::/64 2409:890e:858:711::1/64" ;;
		2409:890d:908:ffe:*) echo "2409:890d:908:ffe::/64 2409:890d:908:ffe::1/64" ;;
		2409:890c:100:abc:*) echo "2409:890c:100:abc::/64 2409:890c:100:abc::1/64" ;;
		2409:890b:200:def:*) echo "2409:890b:200:def::/64 2409:890b:200:def::1/64" ;;
	esac
}

conntrack() {
	echo "conntrack $*" >> "$LOG_FILE"
}

ip() {
	if [ "$1" = "-6" ] && [ "$2" = "-o" ] && [ "$3" = "addr" ] && [ "$4" = "show" ]; then
		cat "$ADDRS_FILE"
		return 0
	fi
	if [ "$1" = "-6" ] && [ "$2" = "addr" ] && [ "$3" = "replace" ]; then
		_addr="$4"
		echo "addr_replace $*" >> "$LOG_FILE"
		grep -v " ${_addr} " "$ADDRS_FILE" > "$ADDRS_FILE.tmp" || :
		if printf '%s' "$*" | grep -q "preferred_lft 0"; then
			printf '6: br-lan inet6 %s scope global deprecated dynamic valid_lft 1800sec preferred_lft 0sec\n' "$_addr" >> "$ADDRS_FILE.tmp"
		else
			printf '6: br-lan inet6 %s scope global dynamic valid_lft 3600sec preferred_lft 1800sec\n' "$_addr" >> "$ADDRS_FILE.tmp"
		fi
		mv -f "$ADDRS_FILE.tmp" "$ADDRS_FILE"
		return 0
	fi
	if [ "$1" = "-6" ] && [ "$2" = "route" ] && [ "$3" = "show" ]; then
		if [ "${9:-}" = "$U60_DEPRECATED_PROTO" ]; then
			grep " proto $U60_DEPRECATED_PROTO\$" "$ROUTES_FILE" || :
		else
			cat "$ROUTES_FILE"
		fi
		return 0
	fi
	if [ "$1" = "-6" ] && [ "$2" = "route" ] && [ "$3" = "add" ]; then
		_pfx="$4"
		_met="$8"
		[ "$9" = proto ] && [ "${10}" = "$U60_DEPRECATED_PROTO" ] || return 1
		[ "${11}" = expires ] && [ "${12}" = "$DEPRECATED_PFX_LFT" ] || return 1
		if grep -q "^$_pfx metric $_met " "$ROUTES_FILE"; then return 2; fi
		printf '%s metric %s proto %s\n' "$_pfx" "$_met" "${10}" >> "$ROUTES_FILE"
		return 0
	fi
	if [ "$1" = "-6" ] && [ "$2" = "route" ] && [ "$3" = "del" ]; then
		_pfx="$4"
		if [ "${7:-}" = "metric" ]; then
			_met="$8"
			if [ "${9:-}" = proto ]; then
				grep -v "^$_pfx metric $_met proto ${10}\$" "$ROUTES_FILE" > "$ROUTES_FILE.tmp" || :
			else
				grep -v "^$_pfx metric $_met " "$ROUTES_FILE" > "$ROUTES_FILE.tmp" || :
			fi
		else
			grep -v "^${_pfx} " "$ROUTES_FILE" > "$ROUTES_FILE.tmp" || :
		fi
		mv -f "$ROUTES_FILE.tmp" "$ROUTES_FILE"
		return 0
	fi
	return 0
}

# 1. History cap (max 3), deduplication & ULA filtering
record_lan_pfx64_history "fd60:b31:5250::/64" "fd60:b31:5250::1/64"
record_lan_pfx64_history "2409:890b:200:def::/64" "2409:890b:200:def::1/64"
record_lan_pfx64_history "2409:890e:858:711::/64" "2409:890e:858:711::1/64"
record_lan_pfx64_history "2409:890d:908:ffe::/64" "2409:890d:908:ffe::1/64"
record_lan_pfx64_history "2409:890e:858:711::/64" "2409:890e:858:711::1/64"
test "$(wc -l < "$PFX_HIST_FILE")" -eq 3
test "$(tail -n 1 "$PFX_HIST_FILE")" = "2409:890e:858:711::/64 2409:890e:858:711::1/64"

# Seed unmanaged static routes and make one collide with a historic prefix.
printf '%s\n' '2001:db8:dead::/48 metric 1024 proto static' \
	'2001:db8:cafe::/64 metric 1024 proto static' \
	'2409:890d:908:ffe::/64 metric 1024 proto static' > "$dir/static"
cp "$dir/static" "$ROUTES_FILE"

# 2. Cold boot after reboot: /tmp/run/u60-active-pfx64 missing, br-lan only has ULA,
#    carrier assigns 2409:890c:100:abc::/64 -> pre-reboot prefixes restored with preferred_lft=0 + metric 1024
printf '6: br-lan inet6 fd60:b31:5250::1/64 scope global valid_lft forever preferred_lft forever\n' > "$ADDRS_FILE"
: > "$LOG_FILE"
deprecate_rotated_lan_prefixes "2409:890c:100:abc::/64" "2409:890c:100:abc::1/64" "1"
grep -q "2409:890e:858:711::1/64 scope global deprecated" "$ADDRS_FILE"
grep -q "^2409:890e:858:711::/64 metric 1024 proto 242$" "$ROUTES_FILE"

# 3. Already-deprecated prefix is NOT re-reset on subsequent redial, while newly rotated live prefix IS deprecated + conntrack flushed
printf '6: br-lan inet6 2409:890c:100:abc::1/64 scope global dynamic valid_lft 3600sec preferred_lft 1800sec\n' >> "$ADDRS_FILE"
printf 'PFX64=2409:890c:100:abc::/64\nWAN6=2409:890c:100:abc::99\nLAN6_ADDR=2409:890c:100:abc::1/64\n' > "$ACT_FILE"
: > "$LOG_FILE"
deprecate_rotated_lan_prefixes "2409:890d:908:ffe::/64" "2409:890d:908:ffe::1/64" "1"
! grep -q "addr_replace .* 2409:890e:858:711::1/64" "$LOG_FILE"
grep -q "addr_replace .* 2409:890c:100:abc::1/64 .* preferred_lft 0" "$LOG_FILE"
grep -q "conntrack -D -f ipv6 -s 2409:890c:100:abc::/64" "$LOG_FILE"

# 4. Expired deprecated address has its metric-1024 return route pruned on 60s tick
grep -v "2409:890e:858:711::1/64" "$ADDRS_FILE" > "$ADDRS_FILE.tmp" && mv -f "$ADDRS_FILE.tmp" "$ADDRS_FILE"
prune_expired_deprecated_lan_routes "2409:890d:908:ffe::/64"
if grep -q "^2409:890e:858:711::/64 " "$ROUTES_FILE"; then exit 1; fi
grep -q "^2409:890c:100:abc::/64 metric 1024 proto 242$" "$ROUTES_FILE"

# 5. IPv4-only fallback removes only our deprecated routes
deprecate_rotated_lan_prefixes "" "" "0"
cmp "$dir/static" "$ROUTES_FILE"

echo "IPv6 prefix deprecation tests passed"
