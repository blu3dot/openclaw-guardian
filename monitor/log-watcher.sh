#!/bin/bash
# monitor/log-watcher.sh — OpenClaw Guardian Phase 1
#
# Real-time gateway log watcher for session bloat detection.
# Runs as a co-process alongside guardian.sh — does NOT restart the gateway itself.
# Communicates bloat detection by writing a trigger file that guardian.sh reads.
#
# Why separate:
#   - `tail -f` on a live log stream is more responsive than polling a snapshot every 30s
#   - Decouples detection from recovery; guardian.sh owns recovery logic
#   - If log-watcher crashes, guardian's fallback polling still works
#
# Usage (called from guardian.sh or run standalone):
#   LOG_WATCH_TARGET=/tmp/openclaw-gateway.log \
#   BLOAT_TRIGGER_FILE=/tmp/guardian-bloat-trigger \
#   bash monitor/log-watcher.sh &
#
# Bloat trigger protocol:
#   When bloat is detected, writes threshold count to BLOAT_TRIGGER_FILE.
#   guardian.sh checks this file each health-check cycle and clears it after response.

set -euo pipefail

LOG_WATCH_TARGET="${LOG_WATCH_TARGET:-/tmp/openclaw-gateway.log}"
BLOAT_TRIGGER_FILE="${BLOAT_TRIGGER_FILE:-/tmp/guardian-bloat-trigger}"
BLOAT_THRESHOLD="${GUARDIAN_BLOAT_THRESHOLD:-5}"
LOG_FILE="${GUARDIAN_LOG:-/tmp/openclaw-guardian.log}"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [log-watcher] $1" | tee -a "$LOG_FILE"
}

# Patterns that indicate LLM failure / session bloat
TIMEOUT_PATTERNS=(
    "LLM request timed out"
    "All models failed"
    "FailoverError"
    "ERR_SOCKET_TIMEOUT"
    "context deadline exceeded"
)

consecutive=0
last_line=""

# Wait for log file to exist (gateway may not be started yet)
wait_for_log() {
    local waited=0
    while [[ ! -f "$LOG_WATCH_TARGET" ]]; do
        sleep 5
        waited=$((waited + 5))
        if [[ $((waited % 60)) -eq 0 ]]; then
            log "Waiting for gateway log at $LOG_WATCH_TARGET (${waited}s elapsed)"
        fi
    done
    log "Gateway log found: $LOG_WATCH_TARGET — starting watch"
}

is_timeout_line() {
    local line="$1"
    for pattern in "${TIMEOUT_PATTERNS[@]}"; do
        if echo "$line" | grep -qi "$pattern"; then
            return 0
        fi
    done
    return 1
}

is_success_line() {
    local line="$1"
    # A successful LLM response resets our timeout counter
    if echo "$line" | grep -qi "200 OK\|response received\|completed\|tokens used"; then
        return 0
    fi
    return 1
}

trigger_bloat() {
    local count="$1"
    log "🚨 Bloat threshold reached ($count consecutive timeouts) — writing trigger"
    echo "$count" > "$BLOAT_TRIGGER_FILE"
}

wait_for_log

# tail -f for real-time streaming; --follow=name handles log rotation
tail -F "$LOG_WATCH_TARGET" 2>/dev/null | while IFS= read -r line; do
    # Skip duplicate lines (some log frameworks repeat context lines)
    [[ "$line" == "$last_line" ]] && continue
    last_line="$line"

    if is_timeout_line "$line"; then
        consecutive=$((consecutive + 1))
        log "⚠️  Timeout signal $consecutive/$BLOAT_THRESHOLD: ${line:0:80}"

        if [[ $consecutive -ge $BLOAT_THRESHOLD ]]; then
            # Don't spam triggers — only write if file doesn't already exist
            if [[ ! -f "$BLOAT_TRIGGER_FILE" ]]; then
                trigger_bloat "$consecutive"
            fi
            # Reset after trigger (guardian.sh clears the file post-response)
            consecutive=0
        fi
    elif is_success_line "$line"; then
        if [[ $consecutive -gt 0 ]]; then
            log "✅ Success line resets timeout counter (was at $consecutive)"
        fi
        consecutive=0
    fi
done

log "Log stream ended — restarting watcher in 10s"
sleep 10
exec "$0"  # restart self if tail exits
