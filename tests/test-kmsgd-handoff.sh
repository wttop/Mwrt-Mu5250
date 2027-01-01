#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Replay only the Stage-0 helper copy and Stage-1 selection in a temporary root.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
src=kernel-7.3.9/mk_openwrt_initramfs.py
sed -n '/^for b in rmtfs /,/^done$/p' "$src" |
    sed 's|/ml-overlay/|./ml-overlay/|g; s|/newroot/|./newroot/|g' >"$work/stage0"
sed -n '/^start_kmsg_recorder() {/,/^}/p' "$src" |
    sed 's|in /usr/sbin/|in ./newroot/usr/sbin/|; s|/dev/kmsg|./fake-kmsg|g' >"$work/stage1"
cd "$work"
grep -q '^for b in ' stage0
# The last optional helper may be absent. Stage 0 continues after this loop.
echo : >>stage0
grep -q '^start_kmsg_recorder() {' stage1
. ./stage1

CUSTOM_BASE=./data
ROOTFS=$CUSTOM_BASE/current
STATE_DIR=$CUSTOM_BASE/state
mkdir -p ml-overlay/usr/sbin newroot/usr/sbin "$ROOTFS/usr/sbin" "$STATE_DIR"
echo fallback >fake-kmsg
cat >ml-overlay/usr/sbin/u60-kmsgd <<'EOF'
#!/bin/sh
echo "$0" >>"$1"
EOF
chmod +x ml-overlay/usr/sbin/u60-kmsgd

check() {
    : >"$STATE_DIR/ml-kmsg.log"
    start_kmsg_recorder
    wait "$KMSG_REC_PID"
    got=$(cat "$STATE_DIR/ml-kmsg.log")
    if [ "$got" != "$1" ]; then
        echo "FAIL: expected $1, got $got" >&2
        exit 1
    fi
    echo "PASS: $got"
}

# A packaged helper must reach the new root and take priority over older copies.
sh stage0
check ./newroot/usr/sbin/u60-kmsgd
cp -p ml-overlay/usr/sbin/u60-kmsgd "$ROOTFS/usr/sbin/"
check ./newroot/usr/sbin/u60-kmsgd
rm -f ml-overlay/usr/sbin/u60-kmsgd newroot/usr/sbin/u60-kmsgd
sh stage0
check "$ROOTFS/usr/sbin/u60-kmsgd"
rm -f "$ROOTFS/usr/sbin/u60-kmsgd"
check fallback
