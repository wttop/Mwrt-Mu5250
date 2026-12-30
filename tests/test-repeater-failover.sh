#!/bin/sh
# Run the real supervisor against a controllable clock and fake udhcpc.
set -eu
dir=$(mktemp -d)
export dir
supervisor=
cleanup() {
	if [ -n "$supervisor" ]; then
		kill -TERM "$supervisor" 2>/dev/null || :
		touch "$dir/end"
		wait "$supervisor" || :
	fi
	rm -f "$dir"/*
	rmdir "$dir"
}
trap cleanup EXIT
file="$(dirname "$0")/../rootfs-overlay/usr/libexec/u60-wifi-dhcp.sh"
# Expand $dir in the sandboxed supervisor, not in sed.
# shellcheck disable=SC2016
sed -e 's|^CONF=.*|CONF=$dir/conf|' \
	-e 's|^WPA_CTRL=.*|WPA_CTRL=$dir/socket|' \
	-e 's|^READY_STAMP=.*|READY_STAMP=$dir/stamp|' \
	-e 's|^STATE_JSON=.*|STATE_JSON=$dir/state|' \
	-e 's|^CARRIER=.*|CARRIER=$dir/carrier|' \
	-e 's|^HOOK=.*|HOOK=$dir/hook|' \
	-e 's|/sbin/udhcpc|"$dir/client"|' \
	-e 's|sleep 1|"$dir/tick"|' "$file" > "$dir/supervisor"
cat > "$dir/hook" <<'HOOK'
#!/bin/sh
test "$interface" = wlan0 && test "$1" = deconfig || exit 1
echo clear >> "$dir/events"
echo '{"active":false}' > "$dir/state"
HOOK
cat > "$dir/client" <<'CLIENT'
#!/bin/sh
test "$*" = "-f -i wlan0 -s $dir/hook -R -t 5 -T 3 -A 8" || exit 1
trap 'echo stop >> "$dir/events"
	if [ -f "$dir/release" ]; then interface=wlan0 "$dir/hook" deconfig; fi
	exit 0' TERM
echo $$ > "$dir/pid"
echo '{"active":true}' > "$dir/state"
echo started >> "$dir/events"
while :; do sleep 0.02; done
CLIENT
cat > "$dir/tick" <<'TICK'
#!/bin/sh
echo tick >> "$dir/ticks"
while [ ! -f "$dir/step" ] && [ ! -f "$dir/end" ]; do sleep 0.01; done
rm -f "$dir/step"
TICK
chmod +x "$dir/hook" "$dir/client" "$dir/tick"
await_count() {
	k=0
	while [ "$(wc -l < "$dir/$1")" -lt "$2" ]; do
		k=$((k + 1))
		[ "$k" -le 300 ] || { cat "$dir/events"; exit 1; }
		sleep 0.01
	done
}
tick() {
	n=$((n + 1))
	touch "$dir/step"
	await_count ticks "$n"
}
touch "$dir/conf" "$dir/socket" "$dir/ticks" "$dir/events"
echo '{"active":true}' > "$dir/state"
echo 0 > "$dir/carrier"
sh "$dir/supervisor" wlan0 &
supervisor=$!
n=1
await_count ticks "$n"
test "$(cat "$dir/events")" = clear
echo 1 > "$dir/carrier"
tick
await_count events 2
echo 0 > "$dir/carrier"
tick; tick
echo 1 > "$dir/carrier"
tick
test "$(wc -l < "$dir/events")" -eq 2
touch "$dir/release"
echo 0 > "$dir/carrier"
tick; tick; tick; tick
test "$(wc -l < "$dir/events")" -eq 4
! kill -0 "$(cat "$dir/pid")" 2>/dev/null || exit 1
rm "$dir/release"
echo 1 > "$dir/carrier"
tick
await_count events 5
kill -TERM "$supervisor"
touch "$dir/end"
wait "$supervisor"
supervisor=
test "$(tr '\n' ' ' < "$dir/events")" = "clear started stop clear started stop clear "
echo 'repeater failover tests passed'
