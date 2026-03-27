# OpenClaw Guardian — Failover Runbook

> For Amantu. Read this when Guardian alerts, or when Cerebro is unresponsive.

---

## Quick Reference

| Symptom | Action |
|---------|--------|
| Discord ping: "Gateway down — starting recovery" | Wait 5 min, Guardian is auto-recovering |
| Discord ping: "All recovery attempts failed" | See Section 1: Manual Gateway Recovery |
| Discord ping: "Session bloat detected" | Wait — Guardian is pruning + restarting |
| Cerebro unreachable (no SSH, Tailscale timeout) | See Section 2: Pi Failover |
| Guardian itself crashed | See Section 3: Restart Guardian |

---

## Section 1: Manual Gateway Recovery

If Guardian has failed 3 times and alerts you:

```bash
# SSH into Cerebro
ssh cerebro  # or via Tailscale: ssh 100.x.x.x

# 1. Check gateway status
openclaw gateway status

# 2. Try doctor first
openclaw doctor --fix

# 3. If still down, hard restart
openclaw gateway stop && sleep 3 && openclaw gateway start

# 4. Check sessions (prune if bloated)
openclaw sessions list | head -20
# If many stale sessions:
openclaw sessions list --json | python3 -c "
import sys, json
sessions = json.load(sys.stdin)
for s in sessions:
    print(s.get('sessionKey'), s.get('kind'), s.get('lastActivity','?')[:19])
"
# Kill stale ones manually:
openclaw sessions delete <sessionKey>

# 5. Verify
openclaw gateway status
```

---

## Section 2: Pi Failover (Phase 2 — not yet implemented)

**Status: PLANNED. Pi failover (Phase 2) is not yet built.**

When Phase 2 is complete, this section will cover:
- Confirming Cerebro is actually down (vs. network blip)
- Promoting Pi gateway
- Re-syncing sessions on Cerebro recovery

For now: if Cerebro is unreachable, Pi is not an automatic fallback. Manual action needed:
1. Determine if Cerebro is hardware-failed or network-isolated
2. If hardware failure: OpenClaw sessions are offline until Cerebro restored
3. If network: restore network, then follow Section 1

---

## Section 3: Restart Guardian

Guardian runs as a pm2 process. If it crashes:

```bash
# Check status
pm2 list | grep guardian

# Restart
pm2 restart openclaw-guardian

# View logs
pm2 logs openclaw-guardian --lines 50

# If pm2 not running, start fresh:
cd ~/Development/openclaw-guardian
DISCORD_WEBHOOK_URL=<your-webhook> pm2 start scripts/guardian.sh --name openclaw-guardian

# Make pm2 persist across reboots (run once):
pm2 save && pm2 startup
```

---

## Section 4: Memory Safety

Guardian **never** runs `git reset --hard` on workspace directories. This is intentional.

Snapshots are written to `/tmp/oc-snapshots/YYYYMMDD-HHMMSS/` before each recovery attempt.
The last 7 snapshots are kept; older ones are automatically pruned.

If you need to restore from a snapshot:
```bash
ls /tmp/oc-snapshots/   # list available
# Restore a specific memory dir:
cp -r /tmp/oc-snapshots/20260327-1045/adze-memory/ ~/.openclaw/workspace-adze/memory/
```

**MEMORY.md is never touched by Guardian.**

---

## Section 5: Configuration

Environment variables (set before starting Guardian):

| Variable | Default | Purpose |
|----------|---------|---------|
| `DISCORD_WEBHOOK_URL` | _(none)_ | Discord webhook for alerts |
| `GUARDIAN_WORKSPACE` | `~/.openclaw/workspace` | Workspace root |
| `GUARDIAN_CHECK_INTERVAL` | `30` | Seconds between health checks |
| `GUARDIAN_MAX_REPAIR` | `3` | Attempts before cooldown |
| `GUARDIAN_COOLDOWN` | `300` | Cooldown seconds after all attempts fail |
| `GUARDIAN_BLOAT_THRESHOLD` | `5` | Consecutive LLM timeouts before bloat response |
| `GUARDIAN_STALE_MINUTES` | `30` | Minutes of inactivity = stale session |
| `GUARDIAN_SNAPSHOT_DIR` | `/tmp/oc-snapshots` | Snapshot destination |

---

## Section 6: Setup (First Time)

```bash
# 1. Clone repo
cd ~/Development
git clone https://github.com/blu3dot/openclaw-guardian.git

# 2. Make executable
chmod +x ~/Development/openclaw-guardian/scripts/guardian.sh

# 3. Set your Discord webhook (get from Discord server settings → Integrations → Webhooks)
export DISCORD_WEBHOOK_URL="https://discord.com/api/webhooks/..."

# 4. Start with pm2
pm2 start ~/Development/openclaw-guardian/scripts/guardian.sh \
  --name openclaw-guardian \
  --env DISCORD_WEBHOOK_URL="$DISCORD_WEBHOOK_URL"

# 5. Persist across reboots
pm2 save
pm2 startup  # follow the printed command

# 6. Verify
pm2 list
pm2 logs openclaw-guardian --lines 20
```

---

*Last updated: 2026-03-27 | Banneker architecture | Adze implementation*
