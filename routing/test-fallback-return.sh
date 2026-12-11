#!/usr/bin/env bash
# Reproduce the cellular-fallback hang: a connection opened while cellular is
# the default route, still transferring when Wi-Fi takes the default back.
#
# Usage: test-fallback-return.sh [--without-fix]
#
#   (no flag)      Expect PASS: the download finishes over wwan.
#   --without-fix  Control. Removes the IPv4 source rule (priority 31050) for
#                  the run, so the download should stall. It is restored on
#                  exit by re-running the installed dispatcher script.
#
# Turns the Wi-Fi radio off, starts a rate-limited ~60 s HTTPS download
# (about 2.4 MB of cellular data), turns Wi-Fi on mid-transfer, then puts
# the radio back the way it found it. Interactive only: refuses a non-TTY.
# Logs go to a fresh directory under ~/.cache/wwan-fallback-test/.
#
# Exit 0 = pass, 1 = fail, 2 = the run did not exercise its case and proves
# nothing, 3 = usage or harness failure.

set -euo pipefail

readonly PRIORITY=31050
readonly DISPATCHER=/etc/NetworkManager/dispatcher.d/90-wwan-source-route
readonly BYTES=2400000
readonly RATE=40K
readonly STALL_SECONDS=20
readonly WIFI_ON_AFTER=12
readonly URL="https://speed.cloudflare.com/__down?bytes=$BYTES"
readonly PROBE=1.1.1.1

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

without_fix=0
case "${1:-}" in
    "") ;;
    --without-fix) without_fix=1 ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        exit 3
        ;;
esac
[ $# -le 1 ] || {
    usage >&2
    exit 3
}

if [ ! -t 0 ]; then
    echo "refusing: stdin is not a terminal (this toggles Wi-Fi)" >&2
    exit 3
fi

log() { printf '%s %s\n' "$(date +%T.%3N)" "$*" | tee -a "$logdir/run.log"; }
default_dev() { ip -4 route get "$PROBE" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'; }

# Wait up to $1 seconds for the default route to leave via $2.
wait_default_dev() {
    local deadline=$((SECONDS + $1))
    while [ "$(default_dev)" != "$2" ]; do
        [ $SECONDS -lt "$deadline" ] || return 1
        sleep 0.5
    done
}

wwan=""
for path in /sys/class/net/wwan*; do
    [ -e "$path" ] && wwan=${path##*/} && break
done
[ -n "$wwan" ] || {
    echo "no wwan interface" >&2
    exit 3
}
wifi=$(nmcli -t -f DEVICE,TYPE device | awk -F: '$2 == "wifi" { print $1; exit }')
[ -n "$wifi" ] || {
    echo "no Wi-Fi device" >&2
    exit 3
}
cell_addr=$(ip -4 -o addr show dev "$wwan" scope global | awk '{ sub("/.*", "", $4); print $4; exit }')
[ -n "$cell_addr" ] || {
    echo "$wwan has no IPv4 address" >&2
    exit 3
}
if ! ip -4 rule show priority "$PRIORITY" | grep -q "from $cell_addr lookup"; then
    echo "source rule for $cell_addr missing; run $DISPATCHER $wwan first" >&2
    exit 3
fi

logdir="$HOME/.cache/wwan-fallback-test/$(date +%Y%m%dT%H%M%S)"
mkdir -p "$logdir"
radio_before=$(nmcli -t -f WIFI general)
mode=$([ $without_fix -eq 1 ] && echo "without-fix (control)" || echo "with fix")
log "mode: $mode; $wwan=$cell_addr, Wi-Fi $wifi radio $radio_before; logs $logdir"

restore() {
    set +e
    [ -n "${curl_pid:-}" ] && kill "$curl_pid" 2> /dev/null
    if [ $without_fix -eq 1 ]; then
        sudo "$DISPATCHER" "$wwan"
        log "source rule restored: $(ip -4 rule show priority "$PRIORITY")"
    fi
    if [ "$radio_before" = enabled ]; then nmcli radio wifi on; else nmcli radio wifi off; fi
    log "Wi-Fi radio left $(nmcli -t -f WIFI general) (was $radio_before)"
}
trap restore EXIT

if [ $without_fix -eq 1 ]; then
    sudo -v
    sudo ip -4 rule del priority "$PRIORITY"
    log "source rule removed for the control run"
fi

nmcli radio wifi off
wait_default_dev 30 "$wwan" || {
    log "NOT EXERCISED: default route never moved to $wwan"
    exit 2
}
log "default route via $wwan"

curl -sS -o /dev/null --limit-rate "$RATE" \
    --speed-limit 1 --speed-time "$STALL_SECONDS" -m 300 \
    -w '%{json}\n' "$URL" > "$logdir/curl.json" 2> "$logdir/curl.err" &
curl_pid=$!
started=$SECONDS
log "download started (pid $curl_pid, $BYTES bytes at $RATE/s)"

# Confirm the socket really took the cellular source address.
src=""
for _ in $(seq 20); do
    src=$(ss -tnpH state established "( dport = :443 )" |
        awk -v p="pid=$curl_pid," 'index($0, p) { sub(":[0-9]+$", "", $3); print $3; exit }')
    [ -n "$src" ] && break
    sleep 0.5
done
log "download socket source: ${src:-unknown}"
if [ "$src" != "$cell_addr" ]; then
    log "NOT EXERCISED: socket is not on the cellular address"
    exit 2
fi

sleep "$WIFI_ON_AFTER"
kill -0 "$curl_pid" 2> /dev/null || {
    log "NOT EXERCISED: download ended before Wi-Fi returned"
    exit 2
}
nmcli radio wifi on
log "Wi-Fi radio on"
if wait_default_dev 60 "$wifi"; then
    switched=$((SECONDS - started))
    log "default route back on $wifi at t+${switched}s"
else
    log "NOT EXERCISED: Wi-Fi never took the default route"
    exit 2
fi
kill -0 "$curl_pid" 2> /dev/null || {
    log "NOT EXERCISED: download finished before the route switched; nothing tested"
    exit 2
}
log "route switched mid-transfer; waiting for the download"

set +e
wait "$curl_pid"
rc=$?
set -e
curl_pid=""
size=$(jq -r '.size_download // 0' "$logdir/curl.json" 2> /dev/null || echo 0)
log "curl rc=$rc, $size/$BYTES bytes, total t+$((SECONDS - started))s; $(cat "$logdir/curl.err")"

if [ $without_fix -eq 0 ]; then
    if [ "$rc" -eq 0 ] && [ "$size" -eq "$BYTES" ]; then
        log "PASS: the cellular-sourced download survived Wi-Fi taking the route"
    else
        log "FAIL: the download did not survive the switch"
        exit 1
    fi
else
    if [ "$rc" -eq 28 ]; then
        log "CONTROL OK: without the rule the download stalled, as in the hang"
    else
        log "CONTROL FAILED: expected a stall (rc 28), got rc $rc"
        exit 1
    fi
fi
