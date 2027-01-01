#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# u60-ctl owns the screen cache, including when its caller discards stdout.
set -eu
cd "$(dirname "$0")/.."
if grep -nE 'u60-scr-sms\.json\.tmp|SMS_CACHE[[:space:]]+"\.tmp' \
    rootfs-overlay/usr/sbin/u60-modemd rootfs-overlay/usr/sbin/u60-bark native-screen/src/state.c; then
    echo 'FAIL: refresh callers must not share a temporary cache file' >&2
    exit 1
fi
if ! command -v ucode >/dev/null 2>&1; then
    echo 'SKIP: ucode not installed'
    exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export U60_STATE_DIR="$work/state" U60_TMP_DIR="$work/tmp" U60_NAS_CTL_BIN="$work/mock-nas"
mkdir "$U60_STATE_DIR" "$U60_TMP_DIR"
cat >"$U60_NAS_CTL_BIN" <<'SH'
#!/bin/sh
[ "$1" = sms-list-raw ] || exit 1
cat "$U60_TMP_DIR/input"
SH
chmod +x "$U60_NAS_CTL_BIN"
cache="$U60_TMP_DIR/u60-scr-sms.json"
ctl=rootfs-overlay/usr/bin/u60-ctl
echo '{"ok":true,"items":[]}' >"$U60_TMP_DIR/input"
ucode "$ctl" sms-list >"$work/expected"
cmp "$work/expected" "$cache"

# One synthetic SMS-DELIVER, reused from test-bark-delivery.sh.
echo '{"ok":true,"items":[{"storage":"nv","index":1,"pdu":"000405810180F60000622191210000320BC3F79B0E8AC966B49B0D"}]}' >"$U60_TMP_DIR/input"
ucode "$ctl" sms-list --readonly >/dev/null
grep -Eq '"count":[[:space:]]*1[,}]' "$cache"
ucode "$ctl" sms-list --readonly >"$work/expected"
cmp "$work/expected" "$cache"

# Simulate overlapping modem, push and screen refreshes.
rm -f "$cache"
pids=""
for mode in normal readonly normal readonly; do
    if [ "$mode" = readonly ]; then
        ucode "$ctl" sms-list --readonly >/dev/null &
    else
        ucode "$ctl" sms-list >/dev/null &
    fi
    pids="$pids $!"
done
for pid in $pids; do wait "$pid"; done
cmp "$work/expected" "$cache"
for f in "$cache".tmp*; do [ ! -e "$f" ] || exit 1; done
echo 'PASS: SMS cache publication, readonly refresh and concurrent writers'
