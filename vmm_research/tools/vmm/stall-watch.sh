#!/bin/bash
# stall-watch.sh: watch a firmware run for a frozen guest screen and capture its state.
#
# Usage: stall-watch.sh <vmm-pid> <png> <log> <dump-dir> [quiet-seconds=180] [max-seconds=14400]
#
# Every 10 s it asks the VMM for a screenshot (SIGUSR1) and compares the PNG and
# the count of "screenshot N (SIGUSR1)" lines with the previous tick:
#   - the count has not grown for 120 s while the VMM lives: the VMM itself is
#     hung. The VMM is sampled into <dump-dir>/vmm-sample.txt and the script exits 3.
#   - the PNG has not changed for quiet-seconds: the guest is stalled. The script
#     sends SIGUSR2 for a state dump (five, two seconds apart), then one more with
#     <dump-dir>/park-and-dump-ram present, which also writes guest RAM and waits
#     for it, and then five more. It exits 2.
# The VMM is never killed. Exit 1 when the VMM exits, 0 at max-seconds.

set -u

if [ $# -lt 4 ]; then
    echo "usage: $0 <vmm-pid> <png> <log> <dump-dir> [quiet-seconds=180] [max-seconds=14400]" >&2
    exit 2
fi
PID=$1
PNG=$2
LOG=$3
DIR=$4
QUIET=${5:-180}
MAX=${6:-14400}

HANG_SECONDS=120
TICK=10
RAM_WAIT=120
RAM_MIN_FREE_KIB=$((6 * 1024 * 1024))
PARK_FILE="$DIR/park-and-dump-ram"

mkdir -p "$DIR" || exit 1

screenshot_count() {
    grep -c 'screenshot [0-9]* (SIGUSR1)' "$LOG" 2>/dev/null || true
}

ram_dump_count() {
    grep -c 'state dump [0-9]*:.*ram /' "$LOG" 2>/dev/null || true
}

png_digest() {
    if [ -f "$PNG" ]; then md5 -q "$PNG"; else echo none; fi
}

dump_state() {
    local i
    for ((i = 0; i < 5; i++)); do
        kill -USR2 "$PID" 2>/dev/null || return 1
        sleep 2
    done
}

start=$(date +%s)
digest=$(png_digest)
digest_since=$start
count=$(screenshot_count)
count_since=$start

while true; do
    if ! kill -0 "$PID" 2>/dev/null; then
        echo "VMM pid $PID is gone"
        exit 1
    fi
    now=$(date +%s)
    if [ $((now - start)) -ge "$MAX" ]; then
        echo "max-seconds ($MAX) reached without a stall"
        exit 0
    fi

    kill -USR1 "$PID" 2>/dev/null
    sleep 5

    new_digest=$(png_digest)
    if [ "$new_digest" != "$digest" ]; then
        digest=$new_digest
        digest_since=$(date +%s)
    fi
    new_count=$(screenshot_count)
    if [ "$new_count" != "$count" ]; then
        count=$new_count
        count_since=$(date +%s)
    fi
    sleep 5

    now=$(date +%s)
    if [ $((now - count_since)) -ge "$HANG_SECONDS" ]; then
        echo "VMM-HANG: no screenshot answer for ${HANG_SECONDS}s while pid $PID is alive"
        sample "$PID" 5 -file "$DIR/vmm-sample.txt" >/dev/null 2>&1
        echo "VMM-HANG: sample written to $DIR/vmm-sample.txt"
        exit 3
    fi
    if [ $((now - digest_since)) -ge "$QUIET" ]; then
        echo "GUEST-STALL: screen unchanged for $((now - digest_since))s; dumping state to $DIR"
        dump_state || { echo "VMM pid $PID is gone"; exit 1; }

        free_kib=$(df -k "$DIR" | awk 'NR == 2 { print $4 }')
        if [ "${free_kib:-0}" -ge "$RAM_MIN_FREE_KIB" ]; then
            before=$(ram_dump_count)
            touch "$PARK_FILE"
            kill -USR2 "$PID" 2>/dev/null
            waited=0
            while [ "$(ram_dump_count)" -le "$before" ] && [ "$waited" -lt "$RAM_WAIT" ]; do
                sleep 1
                waited=$((waited + 1))
            done
            rm -f "$PARK_FILE"
            if [ "$(ram_dump_count)" -le "$before" ]; then
                echo "RAM dump not confirmed within ${RAM_WAIT}s"
            else
                echo "RAM dump written: $(grep 'state dump' "$LOG" | tail -1)"
            fi
        else
            echo "RAM dump skipped: $DIR has ${free_kib:-0} KiB free, less than 6 GiB"
        fi

        dump_state || { echo "VMM pid $PID is gone"; exit 1; }
        echo "GUEST-STALL captured: state files in $DIR"
        exit 2
    fi
done
