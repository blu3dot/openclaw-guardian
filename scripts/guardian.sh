#!/bin/bash
# guardian.sh - OpenClaw Guardian (blu3dot fork)
#
# Monitors OpenClaw Gateway → doctor --fix → restart (NO git reset --hard) → Discord alerts
# Session bloat detection → selective stale-session pruning → restart
# Daily memory snapshot to /tmp/oc-snapshots/ (never overwrites MEMORY.md)
#
# Usage:
#   chmod +x guardian.sh
#   DISCORD_WEBHOOK_URL=https://... pm2 start guardian.sh --name openclaw-guardian
#
# Required: openclaw CLI in PATH, pm2 (for process management)
# Optional: DISCORD_WEBHOOK_URL for alerts

set -euo pipefail

# ── Configuration ──────────────────────────────────────────────────────────────
WORKSPACE="${GUARDIAN_WORKSPACE:-$HOME/.openclaw/workspace}"
LOG_FILE="${GUARDIAN_LOG:-/tmp/openclaw-guardian.log}"
SNAPSHOT_DIR="${GUARDIAN_SNAPSHOT_DIR:-/tmp/oc-snapshots}"
CHECK_INTERVAL="${GUARDIAN_CHECK_INTERVAL:-30}"        # seconds between health checks
MAX_REPAIR_ATTEMPTS="${GUARDIAN_MAX_REPAIR:-3}"        # attempts before cooldown
COOLDOWN_PERIOD="${GUARDIAN_COOLDOWN:-300}"            # seconds to wait after all attempts fail
BLOAT_THRESHOLD="${GUARDIAN_BLOAT_THRESHOLD:-5}"       # consecutive LLM timeouts before bloat response
SESSION_STALE_MINUTES="${GUARDIAN_STALE_MINUTES:-30}"  # minutes of inactivity = stale session
OPENCLAW_CMD="${OPENCLAW_CMD:-openclaw}"
DISCORD_WEBHOOK="${DISCORD_WEBHOOK_URL:-}"
# ───────────────────────────────────────────────────────────────────────────────

# Session bloat detection state
CONSECUTIVE_TIMEOUTS=0

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

notify() {
    local msg="$1"
    if [[ -n "$DISCORD_WEBHOOK" ]]; then
        curl -s -X POST "$DISCORD_WEBHOOK" \
            -H "Content-Type: application/json" \
            -d "{\"content\": \"🛡️ **OpenClaw Guardian**: $msg\"}" \
            >/dev/null 2>&1 || true
    fi
    log "[NOTIFY] $msg"
}

is_gateway_running() {
    $OPENCLAW_CMD gateway status 2>/dev/null | grep -qi "running\|online"
}

# ── Memory Safety ──────────────────────────────────────────────────────────────
# CRITICAL: Never call git reset --hard on workspace directories.
# MEMORY.md is append-only; a hard reset destroys durable context.
# snapshot_memory() is called BEFORE any recovery action.

snapshot_memory() {
    local timestamp
    timestamp=$(date +%Y%m%d-%H%M%S)
    local dest="$SNAPSHOT_DIR/$timestamp"
    mkdir -p "$dest"
    # Copy all workspace memory dirs — non-destructive, no git operations
    for ws in "$HOME"/.openclaw/workspace-*/memory/; do
        if [[ -d "$ws" ]]; then
            local agent_name
            agent_name=$(basename "$(dirname "$ws")")
            cp -r "$ws" "$dest/$agent_name-memory/" 2>/dev/null || true
        fi
    done
    # Also snapshot the shared context
    if [[ -d "$HOME/.openclaw/workspace/shared-context/" ]]; then
        cp -r "$HOME/.openclaw/workspace/shared-context/" "$dest/shared-context/" 2>/dev/null || true
    fi
    log "📦 Memory snapshot → $dest"
    # Rotate: keep last 7 snapshots
    ls -1dt "$SNAPSHOT_DIR"/20* 2>/dev/null | tail -n +8 | xargs rm -rf 2>/dev/null || true
    echo "$dest"
}

# ── Daily Snapshot (replaces git daily-backup) ─────────────────────────────────
# No git operations on workspace — just filesystem copy
daily_snapshot() {
    local today
    today=$(date '+%Y-%m-%d')
    local last_snapshot_file="/tmp/guardian-last-snapshot"
    local last_snapshot=""
    [[ -f "$last_snapshot_file" ]] && last_snapshot=$(cat "$last_snapshot_file")

    if [[ "$last_snapshot" != "$today" ]]; then
        snapshot_memory >/dev/null
        echo "$today" > "$last_snapshot_file"
        log "📦 Daily snapshot complete: $today"
    fi
}

# ── doctor --fix Recovery ─────────────────────────────────────────────────────
try_doctor_fix() {
    log "Attempting openclaw doctor --fix..."
    $OPENCLAW_CMD doctor --fix >> "$LOG_FILE" 2>&1 || true
    sleep 10
    if is_gateway_running; then
        log "doctor --fix succeeded — gateway restored"
        return 0
    fi
    return 1
}

# ── Gateway Restart (safe — no git reset) ────────────────────────────────────
try_gateway_restart() {
    log "Attempting openclaw gateway restart..."
    $OPENCLAW_CMD gateway restart >> "$LOG_FILE" 2>&1 || {
        # Fallback: stop + start
        $OPENCLAW_CMD gateway stop >> "$LOG_FILE" 2>&1 || true
        sleep 3
        $OPENCLAW_CMD gateway start >> "$LOG_FILE" 2>&1 || true
    }
    sleep 15
    if is_gateway_running; then
        log "Gateway restart succeeded"
        return 0
    fi
    return 1
}

# ── Session Bloat Detection ───────────────────────────────────────────────────
# Detects the pattern: repeated "LLM request timed out" with no successes between them.
# On threshold: prunes stale sessions via openclaw API, then restarts gateway.

check_session_bloat() {
    local recent_log
    recent_log=$(tail -n 100 "$LOG_FILE" 2>/dev/null || true)

    # Scan recent gateway log for timeout pattern
    local gateway_log="/tmp/openclaw-gateway.log"
    if [[ -f "$gateway_log" ]]; then
        recent_log=$(tail -n 100 "$gateway_log")
    fi

    if echo "$recent_log" | grep -q "LLM request timed out\|All models failed\|FailoverError"; then
        CONSECUTIVE_TIMEOUTS=$((CONSECUTIVE_TIMEOUTS + 1))
        log "⚠️  LLM timeout signal ($CONSECUTIVE_TIMEOUTS/$BLOAT_THRESHOLD)"
    else
        CONSECUTIVE_TIMEOUTS=0
    fi

    if [[ $CONSECUTIVE_TIMEOUTS -ge $BLOAT_THRESHOLD ]]; then
        log "🚨 Session bloat threshold reached — initiating selective pruning"
        notify "Session bloat detected ($CONSECUTIVE_TIMEOUTS timeouts) — pruning stale sessions"
        prune_stale_sessions
        CONSECUTIVE_TIMEOUTS=0
    fi
}

prune_stale_sessions() {
    # Snapshot before any action
    snapshot_memory >/dev/null

    # openclaw sessions list → find stale (last activity > STALE_MINUTES)
    # If sessions API is not available, fall back to gateway restart only
    #
    # PHASE-1 FIX (Banneker cosmetic note): the original used a `while read | pipe`
    # subshell which trapped the pruned counter inside a child process.
    # Fixed: write stale session keys to a temp file, loop outside the pipe,
    # so the pruned counter increments in the parent shell.
    local pruned=0
    local stale_sessions_file
    stale_sessions_file=$(mktemp)

    if $OPENCLAW_CMD sessions list --json 2>/dev/null | python3 -c "
import sys, json
from datetime import datetime, timezone, timedelta
sessions = json.load(sys.stdin)
stale_cutoff = datetime.now(timezone.utc) - timedelta(minutes=$SESSION_STALE_MINUTES)
stale = [s for s in sessions if s.get('kind') not in ('main', 'current')
         and datetime.fromisoformat(s.get('lastActivity', '2000-01-01T00:00:00Z').replace('Z','+00:00')) < stale_cutoff]
for s in stale:
    print(s['sessionKey'])
" 2>/dev/null > "$stale_sessions_file"; then
        # Loop outside pipe — counter increments in parent shell
        while IFS= read -r session_key; do
            [[ -z "$session_key" ]] && continue
            log "Pruning stale session: $session_key"
            $OPENCLAW_CMD sessions delete "$session_key" 2>/dev/null || true
            pruned=$((pruned + 1))
        done < "$stale_sessions_file"
        log "Stale session pruning complete ($pruned sessions removed)"
    else
        log "Sessions API unavailable — skipping selective pruning, restarting gateway only"
    fi
    rm -f "$stale_sessions_file"

    try_gateway_restart
}

# ── Main Repair Flow ──────────────────────────────────────────────────────────
repair_gateway() {
    snapshot_memory >/dev/null
    notify "Gateway down — starting recovery sequence"

    local attempt=0
    local backoff=0

    while [[ $attempt -lt $MAX_REPAIR_ATTEMPTS ]]; do
        attempt=$((attempt + 1))
        log "Recovery attempt $attempt/$MAX_REPAIR_ATTEMPTS (backoff: ${backoff}s)"
        [[ $backoff -gt 0 ]] && sleep "$backoff"

        if try_doctor_fix; then
            notify "✅ Recovery succeeded via doctor --fix (attempt $attempt)"
            return 0
        fi

        if try_gateway_restart; then
            notify "✅ Recovery succeeded via restart (attempt $attempt)"
            return 0
        fi

        # Exponential backoff: 0, 30, 120
        case $attempt in
            1) backoff=30 ;;
            2) backoff=120 ;;
            *) backoff=120 ;;
        esac
    done

    notify "❌ All recovery attempts failed — human intervention required. Cooling down ${COOLDOWN_PERIOD}s."
    log "Entering cooldown: ${COOLDOWN_PERIOD}s"
    sleep "$COOLDOWN_PERIOD"
}

# ── Log Watcher Trigger Check ─────────────────────────────────────────────────
# Phase 1: log-watcher.sh runs as a co-process and writes to this trigger file
# when it detects bloat. We check it each health cycle and clear it after response.
BLOAT_TRIGGER_FILE="${GUARDIAN_BLOAT_TRIGGER:-/tmp/guardian-bloat-trigger}"

check_bloat_trigger() {
    if [[ -f "$BLOAT_TRIGGER_FILE" ]]; then
        local count
        count=$(cat "$BLOAT_TRIGGER_FILE" 2>/dev/null || echo "?")
        log "🔔 Bloat trigger file detected (count=$count) — initiating prune"
        notify "Session bloat trigger received (${count} consecutive timeouts) — pruning"
        rm -f "$BLOAT_TRIGGER_FILE"
        prune_stale_sessions
    fi
}

# ── Start Co-process Log Watcher (Phase 1) ────────────────────────────────────
start_log_watcher() {
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    local watcher="$script_dir/monitor/log-watcher.sh"
    if [[ -x "$watcher" ]]; then
        LOG_WATCH_TARGET="${GUARDIAN_LOG_TARGET:-/tmp/openclaw-gateway.log}" \
        BLOAT_TRIGGER_FILE="$BLOAT_TRIGGER_FILE" \
        GUARDIAN_BLOAT_THRESHOLD="$BLOAT_THRESHOLD" \
        GUARDIAN_LOG="$LOG_FILE" \
        bash "$watcher" &
        log "📡 Log watcher started (PID $!) for $GUARDIAN_LOG_TARGET"
    else
        log "⚠️  log-watcher.sh not found at $watcher — using polling fallback only"
    fi
}

# ── Main Loop ─────────────────────────────────────────────────────────────────
log "🚀 OpenClaw Guardian started (check=${CHECK_INTERVAL}s, max_repair=${MAX_REPAIR_ATTEMPTS}, bloat_threshold=${BLOAT_THRESHOLD})"
notify "Guardian started on $(hostname)"
mkdir -p "$SNAPSHOT_DIR"

start_log_watcher

while true; do
    daily_snapshot

    if ! is_gateway_running; then
        repair_gateway
    else
        # Check real-time bloat trigger first, then fallback polling
        check_bloat_trigger
        check_session_bloat
    fi

    sleep "$CHECK_INTERVAL"
done
