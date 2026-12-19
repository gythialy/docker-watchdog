# Container observe-only target (example).
#
# Motivating case: an updater container entered a crash loop (SIGILL)
# before writing any log line, so the group of containers it maintained
# silently stopped updating. This target only observes: the live
# container Status decides up/down. RestartCount is cumulative for the
# container lifetime and never resets, so it is reported in the push
# message for traceability and never compared against a threshold.
#
# Never restarts anything; alerts are owned by uptime-kuma.

TARGET_NAME="freshdock"
TARGET_CONTAINER="${TARGET_CONTAINER:-freshdock}"
TARGET_MODE="observe"
KUMA_PUSH_URL="${FRESHDOCK_KUMA_PUSH_URL:-${KUMA_PUSH_URL:-}}"
PUSH_TOKEN="${FRESHDOCK_PUSH_TOKEN:-}"
TARGET_INTERVAL="${FRESHDOCK_INTERVAL:-60}"

check() {
    line=$(inspect_state "$TARGET_CONTAINER") || line=""
    if [ -z "$line" ]; then
        printf "down inspect_failed\n"
        return
    fi
    set -- $line
    status=$1; restarts=$2; exit_code=$3
    case "$status" in
        running) printf "up running_restarts=%s\n" "$restarts" ;;
        restarting) printf "down restarting_exit=%s_restarts=%s\n" "$exit_code" "$restarts" ;;
        *) printf "down status=%s_exit=%s_restarts=%s\n" "$status" "$exit_code" "$restarts" ;;
    esac
}
