#!/bin/sh
# Generic docker watchdog daemon.
#
# Polls one or more target fragments under /usr/local/lib/watchdog/targets/,
# each describing a container to observe (and optionally restart) via
# docker-socket-proxy, and pushes heartbeats to uptime-kuma.
#
# Target fragment contract (sourced by this script):
#   TARGET_NAME       short id, also the state dir name (required)
#   TARGET_CONTAINER  docker container name to inspect (required)
#   TARGET_MODE       observe | restart (default observe)
#   TARGET_INTERVAL   seconds between checks (default 60)
#   KUMA_PUSH_URL     full push URL for this target (optional)
#   check STATE_DIR   prints "<up|down|pending> <msg>"; required
#   restart_container performs the restart; required when MODE=restart
#   confirm_ok        optional; after restart, exit 0 when recovered
#
# Usage:
#   watchdog.sh                 run all targets in loop
#   watchdog.sh --once <name>   print one check result, no push/restart
#   watchdog.sh --restart-only <name> <reason>
set -u

DOCKER_HOST="${DOCKER_HOST:-tcp://docker-socket-proxy:2375}"
API_BASE=$(printf "%s" "$DOCKER_HOST" | sed "s|^tcp://|http://|")
TARGETS_DIR="${TARGETS_DIR:-/usr/local/lib/watchdog/targets}"
STATE_ROOT="${STATE_DIR:-/tmp/watchdog}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-10}"

mkdir -p "$STATE_ROOT"

log() { printf "%s %s\n" "$(date -u "+%Y-%m-%dT%H:%M:%SZ")" "$*"; }

fetch() {
    code=$(curl -sS -o "$2" -w "%{http_code}" --max-time "$HTTP_TIMEOUT" --retry 2 --retry-delay 1 --retry-all-errors "$1" 2>/dev/null) || code=000
    [ -n "$code" ] || code=000
    printf "%s" "$code"
}

# inspect_state prints "<Status> <RestartCount> <ExitCode>" or fails.
inspect_state() {
    out=$(curl -fsS -m 5 "$API_BASE/containers/$1/json" 2>/dev/null) || return 1
    printf "%s" "$out" | jq -r "[.State.Status, (.RestartCount|tostring), (.State.ExitCode|tostring)] | @tsv" 2>/dev/null
}

push() {
    url=$1; status=$2; msg=$3
    [ -n "$url" ] || return 0
    enc=$(printf "%s" "$msg" | jq -Rr @uri)
    if [ "${PUSH_FORMAT:-kuma}" = "gatus" ]; then
        ok=true
        [ "$status" = "down" ] && ok=false
        curl -fsS -m 8 --retry 3 --retry-delay 1 --retry-all-errors -o /dev/null \
            -X POST -H "Authorization: Bearer ${PUSH_TOKEN:-}" "$url?success=$ok&error=$enc" 2>/dev/null \
            || log "action=push_failed target=$TARGET_NAME status=$status"
        return 0
    fi
    curl -fsS -m 8 --retry 3 --retry-delay 1 --retry-all-errors -o /dev/null "$url?status=$status&msg=$enc&ping=" 2>/dev/null \
        || log "action=push_failed target=$TARGET_NAME status=$status"
}

fail_count() { f="$STATE_ROOT/$1/fail"; [ -f "$f" ] && cat "$f" || printf "0"; }
set_fail() { mkdir -p "$STATE_ROOT/$1"; printf "%s" "$2" > "$STATE_ROOT/$1/fail"; }

all_targets() {
    for f in "$TARGETS_DIR"/*.sh; do
        [ -e "$f" ] || continue
        name=$(basename "$f" .sh)
        [ "$name" = "example" ] && continue
        printf "%s\n" "$name"
    done
}

load_target() {
    f="$TARGETS_DIR/$1.sh"
    [ -f "$f" ] || { log "error=target_not_found target=$1"; exit 1; }
    TARGET_NAME=""; TARGET_CONTAINER=""; TARGET_MODE="observe"
    TARGET_INTERVAL=60; KUMA_PUSH_URL=""; PUSH_TOKEN=""
    check() { printf "down no_check_defined\n"; }
    restart_container() { log "action=skip reason=no_restart_defined target=$TARGET_NAME"; return 1; }
    confirm_ok() { return 0; }
    . "$f"
    [ -n "$TARGET_NAME" ] || TARGET_NAME="$1"
    [ -n "$TARGET_CONTAINER" ] || { log "error=missing_container target=$1"; exit 1; }
    STATE_DIR="$STATE_ROOT/$TARGET_NAME"
    mkdir -p "$STATE_DIR"
}

run_cycle() {
    name=$1
    load_target "$name"
    now=$(date +%s); lf="$STATE_DIR/last_run"
    last=0; [ -f "$lf" ] && last=$(cat "$lf")
    if [ $((now - last)) -lt "${TARGET_INTERVAL:-60}" ]; then return 0; fi
    printf "%s" "$now" > "$lf"
    result=$(check "$STATE_DIR")
    state=${result%% *}; detail=${result#* }
    [ "$detail" = "$state" ] && detail=""
    fails=$(fail_count "$TARGET_NAME")

    case "$state" in
        up)
            [ "$fails" -gt 0 ] && log "target=$TARGET_NAME state=up recovered_after=$fails detail=\"$detail\""
            set_fail "$TARGET_NAME" 0
            push "${KUMA_PUSH_URL:-}" up "$detail"
            ;;
        down|pending)
            fails=$((fails + 1)); set_fail "$TARGET_NAME" "$fails"
            if [ "$fails" -eq 1 ]; then
                log "target=$TARGET_NAME state=$state consecutive=1 detail=\"$detail\""
            elif [ $((fails % 10)) -eq 0 ]; then
                log "target=$TARGET_NAME state=$state still_failing consecutive=$fails detail=\"$detail\""
            fi
            if [ "$TARGET_MODE" = "restart" ] && [ "$state" = "down" ]; then
                threshold=${FAIL_THRESHOLD:-2}
                if [ "$fails" -ge "$threshold" ] && restart_budget_ok; then
                    if restart_container "$state"; then
                        date +%s >> "$STATE_DIR/restarts"
                        set_fail "$TARGET_NAME" 0
                        log "target=$TARGET_NAME action=restarted"
                    else
                        log "target=$TARGET_NAME action=restart_failed"
                    fi
                elif [ "$fails" -ge "$threshold" ]; then
                    log "target=$TARGET_NAME action=suppressed reason=hourly_limit"
                fi
            fi
            push "${KUMA_PUSH_URL:-}" down "$detail"
            ;;
        *)
            log "target=$TARGET_NAME state=$state detail=\"$detail\""
            push "${KUMA_PUSH_URL:-}" down "$detail"
            ;;
    esac
}

restart_budget_ok() {
    max=${MAX_RESTARTS_PER_HOUR:-2}
    touch "$STATE_DIR/restarts"
    now=$(date +%s)
    awk -v cutoff=$((now - 3600)) '$1 >= cutoff' "$STATE_DIR/restarts" 2>/dev/null > "$STATE_DIR/restarts.tmp" || true
    mv "$STATE_DIR/restarts.tmp" "$STATE_DIR/restarts"
    used=$(wc -l < "$STATE_DIR/restarts" | tr -d " ")
    [ "$used" -lt "$max" ]
}

case "${1:-}" in
    --once)
        load_target "${2:?target required}"
        check "$STATE_DIR"
        echo
        exit 0
        ;;
    --restart-only)
        load_target "${2:?target required}"
        log "target=$TARGET_NAME action=restart reason=${3:-manual}"
        restart_container "manual" && log "target=$TARGET_NAME action=restarted"
        exit $?
        ;;
esac

log "action=start targets_dir=$TARGETS_DIR api=$API_BASE"
trap "log action=exit; exit 0" TERM INT
while :; do
    for t in $(all_targets); do
        run_cycle "$t"
    done
    tick=${TICK_INTERVAL:-30}
    sleep "$tick"
done
