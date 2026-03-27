// pm2 ecosystem config — OpenClaw Guardian
// Usage:
//   DISCORD_WEBHOOK_URL=https://... pm2 start ecosystem.config.js
//   pm2 save && pm2 startup   (persist across reboots)
//
// Guardian must run as a separate pm2 process — NOT embedded in the gateway.
// A gateway crash must not take the monitor with it.

module.exports = {
  apps: [
    // Phase 1: dedicated log watcher — must start before guardian.sh so the
    // trigger file protocol is ready when guardian's main loop starts.
    {
      name: 'openclaw-guardian-log-watcher',
      script: 'monitor/log-watcher.sh',
      interpreter: '/bin/bash',
      autorestart: true,
      restart_delay: 10000,
      max_restarts: 50,         // log watcher should almost never crash
      min_uptime: '5s',
      out_file: '/tmp/openclaw-guardian-logwatcher.log',
      error_file: '/tmp/openclaw-guardian-logwatcher-err.log',
      merge_logs: true,
      log_date_format: 'YYYY-MM-DD HH:mm:ss',
      env: {
        LOG_WATCH_TARGET: '/tmp/openclaw-gateway.log',
        BLOAT_TRIGGER_FILE: '/tmp/guardian-bloat-trigger',
        GUARDIAN_BLOAT_THRESHOLD: '5',
        GUARDIAN_LOG: '/tmp/openclaw-guardian.log',
      },
      instances: 1,
      exec_mode: 'fork',
    },
    {
      name: 'openclaw-guardian',
      script: 'scripts/guardian.sh',
      interpreter: '/bin/bash',

      // Keep guardian alive — restart on crash with backoff
      autorestart: true,
      restart_delay: 5000,      // 5s before restart after crash
      max_restarts: 20,         // cap restart attempts before pm2 gives up
      min_uptime: '10s',        // must stay up 10s to count as successful start

      // Log management
      out_file: '/tmp/openclaw-guardian.log',
      error_file: '/tmp/openclaw-guardian-err.log',
      merge_logs: true,
      log_date_format: 'YYYY-MM-DD HH:mm:ss',

      // Environment — override any of these via env or .env file
      env: {
        OPENCLAW_CMD: 'openclaw',
        GUARDIAN_CHECK_INTERVAL: '30',
        GUARDIAN_MAX_REPAIR: '3',
        GUARDIAN_COOLDOWN: '300',
        GUARDIAN_BLOAT_THRESHOLD: '5',
        GUARDIAN_STALE_MINUTES: '30',
        GUARDIAN_SNAPSHOT_DIR: '/tmp/oc-snapshots',
        GUARDIAN_LOG: '/tmp/openclaw-guardian.log',
        // Set DISCORD_WEBHOOK_URL in environment before starting:
        // export DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/...
        // pm2 start ecosystem.config.js
      },

      // macOS: don't use cluster mode for shell scripts
      instances: 1,
      exec_mode: 'fork',
    },
  ],
};
