# Cloudflare Tunnel watchdog target (example restart-mode target).
#
# Docker can report cloudflared as running while the tunnel is no longer
# connected to the edge, or while remotely-managed ingress no longer
# covers the public hostname. Restarting the container is the fix then.
# A broken origin looks similar, so every restart decision is gated on
# the tunnel /ready endpoint and the origin health endpoint first.
#
# Required env: CLOUDFLARED_KUMA_PUSH_URL, ORIGIN_URL, PUBLIC_BASE_URL.

TARGET_NAME="cloudflared"
TARGET_CONTAINER="${CF_CONTAINER:-cloudflared}"
TARGET_MODE="restart"
KUMA_PUSH_URL="${CLOUDFLARED_KUMA_PUSH_URL:-${CF_KUMA_PUSH_URL:-${KUMA_PUSH_URL:-}}}"
PUSH_TOKEN="${CLOUDFLARED_PUSH_TOKEN:-}"
TARGET_INTERVAL="${CF_INTERVAL:-60}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-2}"
MAX_RESTARTS_PER_HOUR="${MAX_RESTARTS_PER_HOUR:-2}"
CF_READY_URL="${CF_READY_URL:-http://cloudflared:20241/ready}"
ORIGIN_URL="${ORIGIN_URL:?ORIGIN_URL is required (e.g. http://origin:8080/healthz)}"
PUBLIC_BASE_URL="${PUBLIC_BASE_URL:?PUBLIC_BASE_URL is required (e.g. https://example.com)}"
RESTART_WAIT="${RESTART_WAIT:-90}"
DRY_RUN="${DRY_RUN:-0}"

# classify prints "<state> <detail>"
# state: tunnel|origin|ingress|edge|ok (mapped to up/down/pending by check)
_cf_classify() {
    sd="$1"
    ready_code=$(fetch "$CF_READY_URL" "$sd/ready.body")
    health_code=$(fetch "$PUBLIC_BASE_URL/healthz" "$sd/health.body")
    app_code=$(fetch "$PUBLIC_BASE_URL/app/" "$sd/app.body")
    origin_code=$(fetch "$ORIGIN_URL" "$sd/origin.body")
    detail="ready=$ready_code healthz=$health_code app=$app_code origin=$origin_code"

    if [ "$ready_code" != 200 ]; then echo "tunnel $detail"; return; fi
    if [ "$origin_code" != 200 ]; then echo "origin $detail"; return; fi
    if [ "$health_code" = 404 ] || [ "$app_code" = 404 ]; then echo "ingress $detail"; return; fi
    if grep -qsE "Argo Tunnel error|error code: 1033" "$sd/health.body" "$sd/app.body"; then
        echo "tunnel $detail"; return
    fi
    for code in "$health_code" "$app_code"; do
        case "$code" in
            200|201|202|203|204|301|302|303|304|307|308) ;;
            *) echo "edge $detail"; return ;;
        esac
    done
    echo "ok $detail"
}

check() {
    sd="$1"
    result=$(_cf_classify "$sd")
    kind=${result%% *}; detail=${result#* }
    case "$kind" in
        ok) printf "up %s\n" "$detail" ;;
        tunnel|ingress) printf "down %s_%s\n" "$kind" "$detail" ;;
        *) printf "pending %s_%s\n" "$kind" "$detail" ;;
    esac
}

restart_container() {
    reason="$1"
    log "target=$TARGET_NAME action=restart container=$TARGET_CONTAINER reason=$reason"
    if [ "$DRY_RUN" = 1 ]; then log "target=$TARGET_NAME action=skip dry_run=1"; return 0; fi
    api_base=$(printf "%s" "${DOCKER_HOST:-tcp://docker-socket-proxy:2375}" | sed "s|^tcp://|http://|")
    code=$(curl -sS -m 10 -o /dev/null -w "%{http_code}" -X POST "$api_base/containers/$TARGET_CONTAINER/restart" 2>/dev/null) || code=000
    case "$code" in 200|201|202|204|304) ;; *) log "target=$TARGET_NAME action=restart_failed container=$TARGET_CONTAINER http=$code"; return 1 ;; esac
    waited=0
    while [ "$waited" -lt "$RESTART_WAIT" ]; do
        if [ "$(fetch "$CF_READY_URL" "$STATE_DIR/ready.body")" = 200 ]; then
            log "target=$TARGET_NAME action=restarted ready_after=${waited}s"
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    log "target=$TARGET_NAME action=restart_unconfirmed waited=${RESTART_WAIT}s"
    return 1
}

confirm_ok() {
    [ "$(fetch "$CF_READY_URL" "$STATE_DIR/ready.body")" = 200 ]
}
