#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Test only the reload functions. Never source the HAL setup or talk to a modem.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
STATE_DIR="$work"
flag="$STATE_DIR/airplane-mode.enabled"
events="$work/events"
sed -n -e '/^voice_set_modem_mode() {/,/^}/p' -e '/^modem_graceful_reload() {/,/^}/p' \
    rootfs-overlay/usr/libexec/u60-voice-env.sh |
    sed 's|/usr/sbin/u60-nas-ctl|fake_at|g; s|/etc/init.d/u60-5g|fake_5g|g' >"$work/functions"
if grep -Eq '/(usr|etc|proc|sys|data)/' "$work/functions"; then
    echo "FAIL: unexpected system reference in reload code" >&2
    exit 1
fi
. "$work/functions"

fake_at() {
    echo "$2" >>"$events"
    case "$scenario:$2" in
        at-off:AT+CFUN=0|at-on:AT+CFUN=1) : >"$flag"; return 1 ;;
        fallback:*) return 1 ;;
    esac
    return 0
}
fake_5g() { echo "$1" >>"$events"; }
sleep() {
    if [ "$scenario:$1" = wait:2 ]; then : >"$flag"; fi
}
qmicli() {
    case "$3" in
        --dms-set-operating-mode=*) echo "${3#*=}" >>"$events" ;;
        --dms-get-operating-mode)
            case "$scenario" in
                query) : >"$flag"; echo "Mode: 'low-power'"; return ;;
                online) : >"$flag" ;;
                retry) if [ ! -f "$work/retried" ]; then
                    : >"$work/retried"; echo "Mode: 'low-power'"; return
                fi ;;
            esac
            echo "Mode: 'online'" ;;
        *) exit 2 ;;
    esac
}

failed=0
check() {
    scenario=$1
    shift
    rm -f "$flag"
    : >"$events"
    if [ "$scenario" = before ]; then : >"$flag"; fi
    modem_graceful_reload
    # Compare the complete ordered list of mode changes and service restarts.
    if [ "$(cat "$events")" != "$(printf '%s\n' "$@")" ]; then
        echo "FAIL: $scenario" >&2
        cat "$events" >&2
        failed=1
    else
        echo "PASS: $scenario"
    fi
}
check before
check wait AT+CFUN=0
check at-off AT+CFUN=0
check at-on AT+CFUN=0 AT+CFUN=1
check query AT+CFUN=0 AT+CFUN=1
check online AT+CFUN=0 AT+CFUN=1
check normal AT+CFUN=0 AT+CFUN=1 restart
check fallback AT+CFUN=0 low-power AT+CFUN=1 online restart
check retry AT+CFUN=0 AT+CFUN=1 AT+CFUN=1 restart
exit "$failed"
