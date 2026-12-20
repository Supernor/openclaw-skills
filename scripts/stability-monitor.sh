#!/bin/bash
# Alignment: 5-minute host monitor that alerts on Telegram only when system state changes.
# Role: Check gateway, executor, Bridge, disk, and memory health without spamming repeat failures.
# Dependencies: Reads Docker/container status, Bridge HTTP health, disk and memory stats,
# ops.db presence, and prior state from /root/.openclaw/stability-state.json; writes log/state
# under /root/.openclaw and sends Telegram alerts via `telegram-resolve` + messaging tools.
# Key patterns: Delta-based restart detection compares current restart counters to saved state;
# notification flow is stateful and change-only, so healthy-to-bad and bad-to-changed transitions
# alert once while repeated unchanged failures stay quiet; exit codes distinguish monitor failure
# from monitored-system failure for cron visibility.
# Reference: /root/.openclaw/docs/policy-context-injection.md

set -uo pipefail

# [added 2026-06-12] UPDATE GUARD: while update.sh holds its flock, the gateway
# is INTENTIONALLY stopped (build needs the RAM). On 2026-06-12 this monitor
# restarted the gateway mid-build and pushed the box deep into swap — the exact
# OOM scenario the update redesign exists to prevent. Lock file existing alone
# is not enough (stale file after crash); we require the lock to be actively held.
if [ -f /tmp/openclaw-update.lock ] && ! flock -n /tmp/openclaw-update.lock -c true 2>/dev/null; then
  echo "$(date -u +%FT%TZ) update in progress (lock held) — monitor standing down" >> /root/.openclaw/logs/stability-monitor.log
  exit 0
fi

STATE_FILE="/root/.openclaw/stability-state.json"
LOG="/root/.openclaw/logs/stability-monitor.log"
OPS_DB="/root/.openclaw/ops.db"
TELEGRAM_TARGET=$(telegram-resolve robert)
DISCORD_OPS_ALERTS="1477754571697688627"
CONTAINER="openclaw-openclaw-gateway-1"
HEALTH_PROBE_ATTEMPTS=3
HEALTH_PROBE_DELAY_SECONDS=2
SYSTEMD_RESTART_LOOP_GUARD="/root/.openclaw/scripts/systemd-restart-loop-guard.py"
BRIDGE_RESTART_ALERT_DELTA=10

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $1" >> "$LOG"; }

mission_now() {
  local TEXT="$1"
  python3 - "$TEXT" <<'PY' >/dev/null 2>&1 || true
import datetime, json, os, sys
path = "/root/.openclaw/mission-now-activity.jsonl"
text = sys.argv[1]
os.makedirs(os.path.dirname(path), exist_ok=True)
row = {
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "text": text[:320],
}
with open(path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(row, ensure_ascii=False) + "\n")
PY
}

start_detached() {
  local LOG_NAME="$1"
  shift
  (cd /root/.openclaw/scripts && setsid "$@" >> "/root/.openclaw/logs/${LOG_NAME}.log" 2>&1 < /dev/null &)
}

sql_escape() {
  printf "%s" "$1" | sed "s/'/''/g"
}

open_gateway_downtime_incident() {
  local STATUS="$1"
  local STATUS_ESC DESC_ESC
  STATUS_ESC=$(sql_escape "$STATUS")
  DESC_ESC=$(sql_escape "Gateway container status: ${STATUS}. Opened by stability-monitor.sh after docker inspect reported a non-running state.")
  sqlite3 "$OPS_DB" "
    INSERT INTO incidents (provider, severity, title, description, meta)
    SELECT
      'gateway',
      'high',
      'Gateway downtime',
      '${DESC_ESC}',
      json_object(
        'source', 'stability-monitor.sh',
        'container', '${CONTAINER}',
        'detected_status', '${STATUS_ESC}'
      )
    WHERE NOT EXISTS (
      SELECT 1
      FROM incidents
      WHERE closed_at IS NULL
        AND provider = 'gateway'
        AND title = 'Gateway downtime'
    );
  " >/dev/null 2>&1 || log "INCIDENT: failed to open gateway downtime incident"
}

resolve_gateway_downtime_incident() {
  local RESOLUTION="$1"
  local RESOLUTION_ESC
  RESOLUTION_ESC=$(sql_escape "$RESOLUTION")
  sqlite3 "$OPS_DB" "
    UPDATE incidents
    SET closed_at = strftime('%Y-%m-%dT%H:%M:%SZ','now'),
        resolution = '${RESOLUTION_ESC}'
    WHERE closed_at IS NULL
      AND provider = 'gateway'
      AND title = 'Gateway downtime';
  " >/dev/null 2>&1 || log "INCIDENT: failed to resolve gateway downtime incident"
}

# [alert-signal-cleanup 2026-10-28] delivery ledger: one alert_delivery row per send attempt (HTTP status, ok) so "did Robert get X" is a SQL query. Never fails the caller.
ledger_delivery() {   # ledger_delivery <alert-text-with-tag> <http-or-empty> <ok 0|1> <detail>
  local AID
  AID=$(printf '%s' "$1" | sed -n 's/^\[\(A-[A-Z0-9]\{4\}\)\].*/\1/p' | head -1)
  [ -n "$AID" ] && python3 -I /usr/local/lib/knownself-common/alert_log.py deliver --alert-id "$AID" --channel telegram --http "$2" --ok "$3" --detail "$4" >/dev/null 2>&1
  return 0
}

# Direct Telegram send — bypasses gateway entirely (works when gateway is down)
telegram_direct() {
  local MSG="$1"
  local TOKEN RESPONSE CURL_RC HTTP_STATUS BODY API_RESULT TAGGED
  # Alert id [A-XXXX] + append-only ops.db alert_log row (shared root-owned helper). Helper always exits 0; any failure => original text, alert still goes out.
  TAGGED=$(python3 -I /usr/local/lib/knownself-common/alert_log.py tag --source stability-monitor.sh -- "$MSG" 2>/dev/null) || TAGGED=""
  [ -n "$TAGGED" ] && MSG="$TAGGED"
  if [ -n "${KS_ALERT_SINK:-}" ]; then   # lab/test: append instead of sending
    printf '%s\n' "$MSG" >> "$KS_ALERT_SINK" && return 0
    return 1
  fi
  TOKEN=$(grep '^TELEGRAM_BOT_TOKEN_ROBERT=' /root/openclaw/.env 2>/dev/null | cut -d= -f2- | tr -d '\r')
  [ -z "$TOKEN" ] && TOKEN=$(grep '^TELEGRAM_BOT_TOKEN=' /root/openclaw/.env 2>/dev/null | cut -d= -f2- | tr -d '\r')
  [ -z "$TOKEN" ] && { log "ERROR: telegram_direct token missing WHY: /root/openclaw/.env has no TELEGRAM_BOT_TOKEN_ROBERT or TELEGRAM_BOT_TOKEN value. DO THIS: restore the Robert Telegram bot token in /root/openclaw/.env without printing it. VERIFY: grep -q '^TELEGRAM_BOT_TOKEN_ROBERT=' /root/openclaw/.env"; return 1; }
  [ -z "${TELEGRAM_TARGET:-}" ] && { log "ERROR: telegram_direct chat target missing WHY: telegram-resolve robert returned empty. DO THIS: fix /usr/local/bin/telegram-resolve or its Robert fallback. VERIFY: telegram-resolve robert >/dev/null"; return 1; }

  # [alert-styling 2026-10-29] formatted send (severity headline, bold labels, code spans) through the shared sender; it resends PLAIN on any HTTP 400 and writes the alert_delivery row itself.
  # Recipient unchanged: KS_TG_CHAT carries the chat telegram_direct always used. KS_TG_API_BASE still overrides the API host for no-send canaries. Old curl path: stability-monitor.sh.bak-alertstyle-20261029.
  RESPONSE=$(KS_TG_CHAT="${TELEGRAM_TARGET}" python3 -I /usr/local/lib/knownself-common/alert_log.py send --source stability-monitor.sh -- "$MSG" 2>&1)
  CURL_RC=$?
  if [ "$CURL_RC" -eq 0 ]; then
    log "telegram_direct: Telegram API accepted message"
    return 0
  fi
  log "ERROR: telegram_direct send failed WHY: shared sender returned rc=${CURL_RC}: ${RESPONSE:-no output}. DO THIS: check outbound network/DNS, then the delivery row (sqlite3 'file:/root/.openclaw/ops.db?mode=ro' \"select * from alert_delivery order by id desc limit 3\"). VERIFY: tail -n 20 ${LOG} shows 'telegram_direct: Telegram API accepted message'. Not tried: curl fallback (removed 2026-10-29; backup stability-monitor.sh.bak-alertstyle-20261029)."
  return 1
}

# Bridge single-owner enforcement: /root/bridge-dev/dashboard-api.py must be
# owned by openclaw-bridge-dev.service only. Leave rollback/Corinne Bridge
# processes alone; they use different paths and units.
enforce_bridge_dev_single_owner() {
  local OWNER_PID PIDS PID CMD KILLED STILL_ALIVE
  OWNER_PID=$(systemctl show openclaw-bridge-dev.service -p MainPID --value 2>/dev/null || echo 0)
  [ -z "$OWNER_PID" ] && OWNER_PID=0
  PIDS=$(pgrep -f "/root/bridge-dev/dashboard-api.py" 2>/dev/null || true)
  [ -n "$PIDS" ] || return 0

  KILLED=""
  for PID in $PIDS; do
    [ "$PID" = "$OWNER_PID" ] && continue
    [ -r "/proc/$PID/cmdline" ] || continue
    CMD=$(tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null || true)
    case "$CMD" in
      *"/root/bridge-dev/dashboard-api.py"*) ;;
      *) continue ;;
    esac
    log "SINGLE-OWNER: stopping non-systemd Bridge dev process PID=$PID cmd=${CMD}"
    kill "$PID" 2>/dev/null || true
    sleep 1
    STILL_ALIVE=0
    kill -0 "$PID" 2>/dev/null && STILL_ALIVE=1
    if [ "$STILL_ALIVE" = "1" ]; then
      log "SINGLE-OWNER: force-killing non-systemd Bridge dev process PID=$PID"
      kill -9 "$PID" 2>/dev/null || true
    fi
    KILLED="${KILLED}${PID} "
  done

  if [ -n "$KILLED" ]; then
    mission_now "stability-monitor: stopped non-systemd bridge-dev dashboard-api.py PID(s): ${KILLED}"
    RECOVERED="${RECOVERED}Stopped non-systemd Bridge dev process(es): ${KILLED}. "
  fi
}

# probe_gateway_health — Runs `openclaw health` up to HEALTH_PROBE_ATTEMPTS times.
# Returns 0 (healthy) or 1 (unhealthy). Sets PROBED_HEALTH and HEALTH_PROBE_MODE.
#
# DESIGN DECISIONS (learned the hard way, 2026-05-18):
# 1. Keep BEST probe result, not last. Gateway event loop pressure (max=13s delay)
#    causes intermittent empty output on attempt 3/3, which made BOTH channels look
#    down when only Discord was actually missing. See issue-false-alert-loop-20260518.
# 2. Discord health line is OPTIONAL. Externalized plugins (@openclaw/discord from npm)
#    don't produce a "Discord:" line in `openclaw health` output. The monitor must not
#    require a status line that the gateway doesn't emit. If no "Discord:" line exists,
#    treat as "not checked", not "down".
# 3. Telegram delivery via telegram_direct() bypasses the gateway — it calls the
#    Telegram Bot API directly via curl. This is intentional: alerts must work even
#    when the thing being monitored is broken. But it means "Telegram bot is DOWN"
#    alerts can be delivered via Telegram, which is confusing. The alert text should
#    clarify what's actually down (gateway connection, not Telegram API).
probe_gateway_health() {
  local attempt output tg_ok dc_ok best_output best_tg best_dc
  PROBED_HEALTH=""
  HEALTH_PROBE_MODE="command_failed"
  best_output=""
  best_tg=0
  best_dc=0

  for attempt in $(seq 1 "$HEALTH_PROBE_ATTEMPTS"); do
    # Bound INSIDE the container; killing docker exec alone leaves its CLI alive.
    output=$(timeout --kill-after=5s 40s docker compose -f /root/openclaw/docker-compose.yml exec -T openclaw-gateway timeout --signal=TERM --kill-after=5s 25s openclaw health 2>/dev/null | grep -v "level=warning")
    if [ $? -eq 0 ]; then
      HEALTH_PROBE_MODE="unhealthy"
      tg_ok=0
      dc_ok=0
      echo "$output" | grep -qE "Telegram: (ok|configured|connected|running)" && tg_ok=1
      echo "$output" | grep -qE "Discord: (ok|configured|connected|running)" && dc_ok=1

      # Keep best result across attempts (event loop pressure causes intermittent empty output)
      if [ "$tg_ok" -ge "$best_tg" ]; then
        best_tg=$tg_ok
        best_output="$output"
      fi
      [ "$dc_ok" -gt "$best_dc" ] && best_dc=$dc_ok

      # Discord health line may be absent for externalized plugins — treat missing as "not checked"
      # Only require Discord if the health output actually reports a Discord status line
      local dc_reported=0
      echo "$output" | grep -qE "Discord:" && dc_reported=1

      if [ "$tg_ok" -eq 1 ] && { [ "$dc_ok" -eq 1 ] || [ "$dc_reported" -eq 0 ]; }; then
        [ "$attempt" -gt 1 ] && log "HEALTH: Gateway probe recovered on attempt $attempt/$HEALTH_PROBE_ATTEMPTS"
        HEALTH_PROBE_MODE="healthy"
        PROBED_HEALTH="$output"
        return 0
      fi

      log "HEALTH: Gateway probe attempt $attempt/$HEALTH_PROBE_ATTEMPTS still unhealthy (telegram=$tg_ok discord=$dc_ok)"
    else
      log "HEALTH: Gateway probe attempt $attempt/$HEALTH_PROBE_ATTEMPTS failed to execute"
    fi

    if [ "$attempt" -lt "$HEALTH_PROBE_ATTEMPTS" ]; then
      sleep "$HEALTH_PROBE_DELAY_SECONDS"
    fi
  done

  # Use best output across all attempts, not just last (protects against intermittent empty responses)
  PROBED_HEALTH="${best_output:-$output}"
  return 1
}

CHECK_ERRORS=0
RESTART_COUNT=0
BRIDGE_RESTART_COUNT=0

# [added 2026-10-08] MAINTENANCE FLAG: /root/.openclaw/state/maintenance-mode (set via `maintenance-mode on <min>`).
# Valid flag => deliberate downtime, skip ALL checks/restarts (the 9.9 cutover was auto-restarted 2 min in, no flag existed).
# Expired flag => ignored + ONE alert (gate script dedupes), so a forgotten flag can never become a silent outage.
MG_OUT=$(python3 /root/.openclaw/scripts/maintenance-gate.py check 2>&1); MG_RC=$?
if [ "$MG_RC" -eq 0 ]; then
  log "maintenance hold: $MG_OUT - monitor standing down (no checks, no restarts)"
  # annotate-never-swallow: record the held cycle against the expected-events window (best-effort; flag semantics unchanged)
  python3 /root/.openclaw/scripts/expected-window.py check stability-monitor >/dev/null 2>&1 || true
  exit 0
elif [ "$MG_RC" -eq 2 ]; then
  log "ALERT: $MG_OUT"
  telegram_direct "$MG_OUT"
fi

# Initialize state file if missing
if [ ! -f "$STATE_FILE" ]; then
  echo '{"gateway":"unknown","telegram":"unknown","discord":"unknown","rate_limited":false,"last_alert":"","consecutive_failures":0}' > "$STATE_FILE"
fi

PREV_STATE=$(cat "$STATE_FILE") || { log "CHECK FAILED: read state file"; CHECK_ERRORS=$((CHECK_ERRORS+1)); PREV_STATE='{}'; }
ALERTS=""
RECOVERED=""
GATEWAY_WAS_DOWN_THIS_RUN=0
RECOVERY_SOURCE=""
DISCORD_HEALTH_DEGRADED=0
DISCORD_DELIVERY_OK=""   # set to 0/1 by send_alert; empty means delivery was never attempted this run

# Early host-pressure indicator (used ONLY to soften health-degradation wording): a stalled
# gateway event loop under CPU/memory pressure makes `openclaw health` emit transient bad/partial
# statuses even when the Discord/Telegram DELIVERY paths still work. Full remediation is in
# Checks 5/5b below — this is a cheap read, not a replacement for them.
HOST_UNDER_PRESSURE=0
_NCPU_EARLY=$(nproc 2>/dev/null || echo 2)
_LOAD_EARLY=$(awk '{printf "%d", $1}' /proc/loadavg 2>/dev/null || echo 0)
_MEM_EARLY=$(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 9999)
if [ "$_LOAD_EARLY" -gt "$_NCPU_EARLY" ] || [ "$_MEM_EARLY" -lt 600 ]; then
  HOST_UNDER_PRESSURE=1
fi

# Check 1: Is the gateway container running?
CONTAINER_STATUS=$(docker inspect --format '{{.State.Status}}' "$CONTAINER" 2>/dev/null) || { log "CHECK FAILED: docker inspect"; CHECK_ERRORS=$((CHECK_ERRORS+1)); CONTAINER_STATUS="missing"; }
if [ "$CONTAINER_STATUS" != "running" ]; then
  GATEWAY_WAS_DOWN_THIS_RUN=1
  RECOVERY_SOURCE="$CONTAINER_STATUS"
  ALERTS="${ALERTS}Gateway container is ${CONTAINER_STATUS}. "
  log "ALERT: Gateway $CONTAINER_STATUS"
  open_gateway_downtime_incident "$CONTAINER_STATUS"

  # Auto-restart gateway with cooldown (10 min between attempts)
  COOLDOWN_FILE="/root/.openclaw/.gateway-restart-cooldown"
  COOLDOWN_SECONDS=600
  LAST_RESTART=$(stat -c %Y "$COOLDOWN_FILE" 2>/dev/null || echo 0)
  NOW_EPOCH=$(date +%s)
  if [ $((NOW_EPOCH - LAST_RESTART)) -gt $COOLDOWN_SECONDS ]; then
    log "AUTO-RESTART: Attempting gateway restart via safe script"
    touch "$COOLDOWN_FILE"
    if /root/.openclaw/scripts/gateway-restart-safe.sh "${TELEGRAM_TARGET}" "stability-monitor: $CONTAINER_STATUS" --force 2>&1; then
      log "AUTO-RESTART: Gateway recovered (safe restart)"
      telegram_direct "Auto-restart: Gateway recovered. All services resuming."
      RECOVERED="${RECOVERED}Gateway auto-restarted. "
      CONTAINER_STATUS="running"
    else
      RESTART_EXIT=$?
      log "AUTO-RESTART: Safe restart failed (exit $RESTART_EXIT)"
      telegram_direct "ALERT: Gateway auto-restart FAILED (exit $RESTART_EXIT). Manual intervention needed."
    fi
  else
    log "AUTO-RESTART: Cooldown active (last attempt $((NOW_EPOCH - LAST_RESTART))s ago)"
  fi
fi

# Check 2: Is the gateway healthy? (only if container is running)
if [ "$CONTAINER_STATUS" = "running" ]; then
  probe_gateway_health
  HEALTH="$PROBED_HEALTH"
  if [ "$HEALTH_PROBE_MODE" = "command_failed" ]; then
    log "CHECK FAILED: openclaw health"
    CHECK_ERRORS=$((CHECK_ERRORS+1))
    HEALTH="HEALTH_CHECK_FAILED"
  fi

  # Telegram bot status
  # What this checks: `openclaw health` output for "Telegram: (ok|configured|connected|running)"
  # If missing: either (a) gateway event loop pressure caused empty output (transient, retry helped),
  # or (b) Telegram plugin genuinely failed. Note: this alert is delivered via telegram_direct() which
  # calls the Telegram API directly, bypassing the gateway. So receiving this alert via Telegram
  # proves the Telegram API works — the issue is the GATEWAY'S connection, not Telegram itself.
  if echo "$HEALTH" | grep -qE "Telegram: (ok|configured|connected|running)"; then
    if echo "$PREV_STATE" | python3 -c "import json,sys; s=json.load(sys.stdin); exit(0 if s.get('telegram')=='down' else 1)" 2>/dev/null; then
      RECOVERED="${RECOVERED}Telegram bot recovered. "
    fi
  elif [ "$HEALTH_PROBE_MODE" = "command_failed" ]; then
    # [relayaudit 2026-10-13] WHAT: `openclaw health` could not RUN (docker exec timed out / container OOM-squeezed) - that is NOT proof Telegram is down.
    # 29 pages 10-09..10-10 said "Telegram gateway connection is DOWN" while Robert was chatting through it. Page only after 3 consecutive runs (~15 min), honest wording.
    HPF_FILE="/root/.openclaw/state/health-probe-fail-count"
    # [roothole 2026-10-29] state/ is uid-1000 (container) writable and bash $((..)) EXECUTES text like a[$(cmd)] as root: only 1-6 plain digits may reach arithmetic (scar:stability-monitor-counter-arith-rce-20261029). Write below unchanged (symlink-safe write = tomorrow).
    HPF=""; [ -f "$HPF_FILE" ] && HPF=$(head -c 16 -- "$HPF_FILE" 2>/dev/null | head -n 1)
    if ! [[ "$HPF" =~ ^[0-9]{1,6}$ ]]; then [ -n "$HPF" ] && log "WARN health-probe counter $HPF_FILE held non-numeric/oversized text (${#HPF} chars, not shown); treated as 0. DO THIS: ls -la $HPF_FILE; echo 0 > it only if a regular file. VERIFY: it holds digits"; HPF=0; fi
    HPF=$((10#$HPF + 1)); echo "$HPF" > "$HPF_FILE"
    if [ "$HPF" -ge 3 ]; then
      ALERTS="${ALERTS}Gateway health probe could not run ${HPF} checks in a row (the openclaw health command timed out; container is ${CONTAINER_STATUS}, so this usually means gateway memory/CPU pressure, not a Telegram outage - see 'gateway-memory-watchdog' and logs/stability-monitor.log). "
    fi
    log "ALERT: health probe could not run (consecutive=$HPF; pages at 3)"
  else
    ALERTS="${ALERTS}Telegram gateway connection is DOWN (Telegram API itself may be fine — this alert was sent directly). "
    log "ALERT: Telegram down (gateway connection, not API — alert sent via telegram_direct)"
  fi
  [ "$HEALTH_PROBE_MODE" != "command_failed" ] && echo 0 > /root/.openclaw/state/health-probe-fail-count

  # Discord bot status — only alert if health output actually reports a Discord line.
  # WHY CONDITIONAL: Since v2026.5.0, Discord is an externalized npm plugin (@openclaw/discord).
  # If the plugin isn't loaded or version-mismatched, `openclaw health` emits NO "Discord:" line.
  # Alerting on a missing line creates a permanent false-positive loop (see issue-false-alert-loop-20260518).
  # If you see "Discord: <bad-status>" that's a real problem. If no Discord line at all, check:
  #   1. Is plugin installed? `openclaw plugins list | grep discord`
  #   2. Is plugin version compatible? Must be <= gateway version. See procedure-discord-plugin-update.
  #   3. Check gateway logs for "[discord] channel exited" — SDK version mismatch.
  # TWO DISCORD PATHS: Bot (via gateway plugin) handles DMs/channels. Webhooks (reactor-post.sh)
  # handle ops updates independently. Robert may still see Discord updates even when bot is down.
  # TRUTHFUL WORDING (task #3772, 2026-07-03): a degraded/partial Discord health line does NOT
  # prove the bot is down. Under host CPU/memory pressure the gateway event loop stalls and
  # `openclaw health` emits a transient non-healthy Discord status (or cut output) while the
  # Discord DELIVERY path still works — proven every time this very alert is delivered to Discord
  # (send_alert below returns a message id). So we separate two independent signals:
  #   (a) connector HEALTH degraded  — the health probe line isn't ok/configured/connected/running
  #   (b) DELIVERY failed            — a live `openclaw message send` to Discord returns no message id
  # We only ever claim the bot is DOWN when BOTH fail (reconciled after send, below). Until then the
  # wording says "health degraded" / "delivery path may still work", never "bot is DOWN".
  # Robert flagged the old wording: a "Discord bot is DOWN" Telegram alert that also arrived in Discord.
  if echo "$HEALTH" | grep -qE "Discord:"; then
    if echo "$HEALTH" | grep -qE "Discord: (ok|configured|connected|running)"; then
      if echo "$PREV_STATE" | python3 -c "import json,sys; s=json.load(sys.stdin); exit(0 if s.get('discord') in ('down','degraded') else 1)" 2>/dev/null; then
        RECOVERED="${RECOVERED}Discord bot recovered. "
      fi
    else
      DISCORD_HEALTH_DEGRADED=1
      DISCORD_HEALTH_STATUS=$(echo "$HEALTH" | grep -oiE "Discord:[[:space:]]*[A-Za-z0-9_.-]+" | head -1 | sed -E 's/.*Discord:[[:space:]]*//')
      [ -z "$DISCORD_HEALTH_STATUS" ] && DISCORD_HEALTH_STATUS="unknown/empty"
      if [ "$HOST_UNDER_PRESSURE" = "1" ]; then
        ALERTS="${ALERTS}Discord health check degraded during host pressure (status: ${DISCORD_HEALTH_STATUS}); delivery path still may work — this alert is being sent to Discord as a live delivery test. "
        log "ALERT: Discord health degraded under host pressure (status='${DISCORD_HEALTH_STATUS}') — NOT declaring bot down; delivery verified after send"
      else
        ALERTS="${ALERTS}Discord connector health degraded (status: ${DISCORD_HEALTH_STATUS}); verifying delivery — if this alert reached Discord the bot is up, only the health line was stale. "
        log "ALERT: Discord health degraded (status='${DISCORD_HEALTH_STATUS}') — delivery verification pending, not yet declaring down"
      fi
    fi
  else
    log "INFO: No Discord health line — plugin may not be loaded. See procedure-discord-plugin-update chart."
  fi

  # Check 3: Rate limit storm detection (>10 errors in last 5 min)
  ERROR_COUNT=$(docker compose -f /root/openclaw/docker-compose.yml logs --since=5m openclaw-gateway 2>&1 | grep -c "rate limit reached") || ERROR_COUNT=0
  if [ "$ERROR_COUNT" -gt 10 ]; then
    ALERTS="${ALERTS}Rate limit storm: ${ERROR_COUNT} rate-limit errors in 5 min. "
    log "ALERT: Rate limit storm ($ERROR_COUNT errors)"
  fi

  # Check 4a: Codex OAuth failure detection
  CODEX_ERRORS=$(docker compose -f /root/openclaw/docker-compose.yml logs --since=5m openclaw-gateway 2>&1 | grep -ci "token refresh failed\|oauth token refresh failed\|openai-codex.*401\|openai-codex.*unauthorized") || CODEX_ERRORS=0
  if [ "$CODEX_ERRORS" -gt 0 ]; then
    # Only trigger reauth if no recent codex-reauth task exists (pending, in_progress, OR blocked in last 2h)
    # Previous bug: only checked pending/in_progress, so blocked reauths were invisible → 20 spawned overnight
    PENDING_REAUTH=$(python3 -c "
import sqlite3, json
conn = sqlite3.connect('$OPS_DB')
conn.execute('PRAGMA busy_timeout=5000')
rows = conn.execute(\"\"\"SELECT meta FROM tasks
    WHERE status IN ('pending','in_progress','blocked')
    AND meta IS NOT NULL
    AND created_at > strftime('%Y-%m-%dT%H:%M:%SZ','now', '-2 hours')\"\"\").fetchall()
count = sum(1 for r in rows if 'codex-reauth' in (json.loads(r[0]).get('host_op','') if r[0] else ''))
print(count)
conn.close()
" 2>/dev/null) || PENDING_REAUTH=0
    if [ "$PENDING_REAUTH" = "0" ]; then
      # Step 1: Try sync first (no human needed — copies host CLI tokens to gateway)
      log "ALERT: Codex OAuth failure detected — attempting auto-sync"
      SYNC_RESULT=$(/root/.openclaw/scripts/sync-codex-auth.sh 2>&1) || true
      if echo "$SYNC_RESULT" | grep -q "Tokens synced"; then
        log "AUTO-HEALED: Codex tokens synced from host CLI to gateway (no human needed)"
        ALERTS="${ALERTS}Codex OAuth auto-healed — tokens synced from host CLI. "
      else
        # Step 2: Sync failed (host tokens also expired) — send reauth link to Telegram
        python3 -c "
import sqlite3
conn = sqlite3.connect('$OPS_DB')
conn.execute('PRAGMA busy_timeout=5000')
conn.execute('''INSERT INTO tasks (agent, task, meta, urgency, status) VALUES (?, ?, ?, ?, 'pending')''',
    ('stability-monitor', 'Codex reauth (auto-sync failed, need human auth)', '{\"host_op\":\"codex-reauth-telegram\",\"chat_id\":\"8561305605\",\"auto\":true}', 'critical'))
conn.commit()
conn.close()
" 2>/dev/null
        ALERTS="${ALERTS}Codex OAuth errors detected — auto-sync failed, reauth link sent to Telegram. "
        log "ALERT: Codex auto-sync failed, reauth-telegram task created"
      fi
    else
      log "INFO: Codex OAuth errors detected but reauth already pending"
    fi
  fi

  # Check 4: Crash loop detection — compare against stored baseline, not zero
  # Docker RestartCount is cumulative lifetime. We detect NEW restarts since last check.
  RESTART_COUNT=$(docker inspect --format '{{.RestartCount}}' "$CONTAINER" 2>/dev/null) || { log "CHECK FAILED: docker restart count"; CHECK_ERRORS=$((CHECK_ERRORS+1)); RESTART_COUNT=0; }
  PREV_RESTARTS=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(int(json.load(sys.stdin).get('restart_count',0)))" 2>/dev/null) || PREV_RESTARTS=0
  NEW_RESTARTS=$((RESTART_COUNT - PREV_RESTARTS))
  if [ "$NEW_RESTARTS" -gt 3 ]; then
    ALERTS="${ALERTS}Gateway in restart loop (${NEW_RESTARTS} new restarts since last check). "
    log "ALERT: Restart loop ($NEW_RESTARTS new, $RESTART_COUNT total)"
  fi
fi

# Check 4b: systemd restart-loop guard for all services.
# Detects NRestarts deltas over a 15-minute window, alerts via direct Telegram,
# and stops units after a higher threshold so crash loops cannot flood syslog.
if [ -x "$SYSTEMD_RESTART_LOOP_GUARD" ]; then
  SYSTEMD_LOOP_OUT=$("$SYSTEMD_RESTART_LOOP_GUARD" 2>&1)
  SYSTEMD_LOOP_RC=$?
  if [ "$SYSTEMD_LOOP_RC" -ne 0 ]; then
    CHECK_ERRORS=$((CHECK_ERRORS+1))
    log "CHECK FAILED: systemd restart-loop guard rc=$SYSTEMD_LOOP_RC output=${SYSTEMD_LOOP_OUT}"
  elif [ -n "$SYSTEMD_LOOP_OUT" ]; then
    log "SYSTEMD LOOP GUARD: ${SYSTEMD_LOOP_OUT}"
  fi
else
  CHECK_ERRORS=$((CHECK_ERRORS+1))
  log "CHECK FAILED: systemd restart-loop guard missing or not executable"
fi

# Check 5: Memory pressure — detect AND remediate
PRESSURE_FLAG="/root/.openclaw/pressure-mode"
RELIEF_SCRIPT="/root/.openclaw/scripts/pressure-relief.sh"
MEM_AVAIL_MB=$(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo) || { log "CHECK FAILED: meminfo"; CHECK_ERRORS=$((CHECK_ERRORS+1)); MEM_AVAIL_MB=9999; }

if [ "$MEM_AVAIL_MB" -lt 500 ]; then
  MEM_TOTAL_MB=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
  SWAP_USED=$(awk '/SwapTotal/ {t=$2} /SwapFree/ {f=$2} END {printf "%d", (t-f)/1024}' /proc/meminfo)
  KSWAPD_CPU=$(ps -eo comm,%cpu --no-headers | awk '/kswapd/ {print $2}') || KSWAPD_CPU="?"

  # Determine tier and run pressure relief
  if [ "$MEM_AVAIL_MB" -lt 200 ]; then
    RELIEF_TIER=3
    ALERTS="${ALERTS}CRITICAL memory: ${MEM_AVAIL_MB}MB available of ${MEM_TOTAL_MB}MB. Auto-relief TIER 3 triggered. "
  elif [ "$MEM_AVAIL_MB" -lt 300 ]; then
    RELIEF_TIER=2
    ALERTS="${ALERTS}HIGH memory pressure: ${MEM_AVAIL_MB}MB available of ${MEM_TOTAL_MB}MB. Auto-relief TIER 2 triggered. "
  else
    RELIEF_TIER=1
    ALERTS="${ALERTS}Memory pressure: ${MEM_AVAIL_MB}MB available of ${MEM_TOTAL_MB}MB. Auto-relief TIER 1 triggered. "
  fi
  ALERTS="${ALERTS}(swap: ${SWAP_USED}MB, kswapd0: ${KSWAPD_CPU}% CPU). "
  log "ALERT: Memory ${MEM_AVAIL_MB}MB — triggering pressure-relief tier $RELIEF_TIER"

  # Run pressure relief (local bash, no dependencies)
  if [ -x "$RELIEF_SCRIPT" ]; then
    RELIEF_OUT=$("$RELIEF_SCRIPT" "$RELIEF_TIER" 2>&1) || true
    log "RELIEF: $RELIEF_OUT"
    ALERTS="${ALERTS}Relief result: ${RELIEF_OUT}. "
  else
    log "ERROR: pressure-relief.sh not found or not executable"
  fi
fi

# Check 5a: Swap usage > 75% means the safety net is running out
SWAP_TOTAL_KB=$(awk '/SwapTotal/ {print $2}' /proc/meminfo) || SWAP_TOTAL_KB=0
if [ "$SWAP_TOTAL_KB" -gt 0 ]; then
  SWAP_FREE_KB=$(awk '/SwapFree/ {print $2}' /proc/meminfo)
  SWAP_USED_PCT=$(( (SWAP_TOTAL_KB - SWAP_FREE_KB) * 100 / SWAP_TOTAL_KB ))
  if [ "$SWAP_USED_PCT" -gt 75 ]; then
    ALERTS="${ALERTS}Swap ${SWAP_USED_PCT}% used — safety net nearly exhausted. "
    log "ALERT: Swap ${SWAP_USED_PCT}% used"
    # Escalate to tier 2 relief if not already triggered
    if [ "$MEM_AVAIL_MB" -ge 500 ] && [ -x "$RELIEF_SCRIPT" ]; then
      RELIEF_OUT=$("$RELIEF_SCRIPT" 2 2>&1) || true
      log "RELIEF (swap-triggered): $RELIEF_OUT"
    fi
  fi
fi

# Check 5b: CPU load average > 3x vCPU count = sustained saturation
NCPU=$(nproc) || NCPU=2
LOAD_1M=$(awk '{printf "%d", $1}' /proc/loadavg) || LOAD_1M=0
LOAD_THRESHOLD=$((NCPU * 3))
if [ "$LOAD_1M" -gt "$LOAD_THRESHOLD" ]; then
  LOAD_FULL=$(cut -d' ' -f1-3 /proc/loadavg)
  # [alert-signal-cleanup 2026-10-28] CPU spikes are board-only (they were paired with disk texts); relief below still runs. A real sustained fault shows in memory/swap/stuck-task alerts.
  python3 /usr/local/lib/knownself-common/alert_route.py note cpu "CPU saturated at $(date -u +%H:%M)Z: load avg ${LOAD_FULL} on ${NCPU} vCPUs (single spikes are board-only; memory/swap/stuck-task checks still page)" >/dev/null 2>&1 || log "WARN board note for CPU spike failed (alert_route.py)"
  log "ALERT(board-only): CPU saturated — load ${LOAD_FULL} on ${NCPU} cores"
  # CPU saturation with memory pressure = enable pressure mode to defer agent work
  if [ ! -f "$PRESSURE_FLAG" ] && [ -x "$RELIEF_SCRIPT" ]; then
    "$RELIEF_SCRIPT" 2 >/dev/null 2>&1 || true
    log "RELIEF: CPU saturation triggered tier 2 (pressure mode enabled)"
  fi
fi

# Check 5c: Stuck task detection — in_progress for >15 min = something is hung
STUCK_TASKS=$(sqlite3 "$OPS_DB" "SELECT COUNT(*) FROM tasks WHERE status='in_progress' AND updated_at < strftime('%Y-%m-%dT%H:%M:%SZ','now', '-15 minutes');" 2>/dev/null) || STUCK_TASKS=0
if [ "$STUCK_TASKS" -gt 0 ]; then
  STUCK_IDS=$(sqlite3 "$OPS_DB" "SELECT id FROM tasks WHERE status='in_progress' AND updated_at < strftime('%Y-%m-%dT%H:%M:%SZ','now', '-15 minutes') LIMIT 5;" 2>/dev/null)
  ALERTS="${ALERTS}${STUCK_TASKS} task(s) stuck in_progress >15 min (IDs: ${STUCK_IDS}). FIX: unstick via Bridge or cancel. "
  log "ALERT: $STUCK_TASKS stuck in_progress tasks: $STUCK_IDS"
  # Auto-cancel tasks stuck >30 min (they're dead)
  sqlite3 "$OPS_DB" "
    UPDATE tasks SET status='cancelled',
      outcome=COALESCE(outcome,'') || ' [auto-cancelled: stuck in_progress >30 min, detected by stability-monitor]',
      updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
    WHERE status='in_progress' AND updated_at < strftime('%Y-%m-%dT%H:%M:%SZ','now', '-30 minutes');
  " 2>/dev/null
fi

# Check 5c: Pressure mode recovery — clear flag when resources are healthy again
if [ -f "$PRESSURE_FLAG" ] && [ "$MEM_AVAIL_MB" -gt 1000 ] && [ "$LOAD_1M" -le "$((NCPU * 2))" ]; then
  # [alert-signal-cleanup 2026-10-28] 45 "Recovery: Pressure mode cleared" texts in 14 days = the disk-relief flap partner. Only a pressure episode that lasted over an hour is news.
  PRESSURE_AGE_S=$(( $(date +%s) - $(stat -c %Y "$PRESSURE_FLAG" 2>/dev/null || date +%s) ))
  rm -f "$PRESSURE_FLAG"
  log "RECOVERED: Pressure mode cleared (${MEM_AVAIL_MB}MB available, load ${LOAD_1M}, flag age ${PRESSURE_AGE_S}s)"
  if [ "$PRESSURE_AGE_S" -gt 3600 ]; then
    RECOVERED="${RECOVERED}Pressure mode cleared after $((PRESSURE_AGE_S/60)) min — resources healthy. "
  fi
fi

# Check 6: Ollama (embedding service)
if ! curl -s http://172.17.0.1:11434/api/tags >/dev/null 2>&1; then
  ALERTS="${ALERTS}Ollama is DOWN (embeddings broken). "
  log "ALERT: Ollama down"
fi

# Check 7: Disk space — detect AND remediate
DISK_PCT=$(df / | awk 'NR==2 {print $5}' | tr -d '%') || { log "CHECK FAILED: df"; CHECK_ERRORS=$((CHECK_ERRORS+1)); DISK_PCT=0; }
DISK_FREE_GB=$(df -BG / | awk 'NR==2 {print $4}' | tr -d 'G') || DISK_FREE_GB="?"

if [ "$DISK_PCT" -gt 75 ]; then
  # [alert-hygiene 2026-10-22] The old text said "Auto-relief DISK TIER N triggered." unconditionally, even when relief was a no-op. Relief text reports the MEASURED before/after.
  # [alert-signal-cleanup 2026-10-28] Disk no longer rides ALERTS (169 disk-pressure + 45 recovery texts / 14 days for ONE chronic 90% disk, relief frees 0 B).
  # disk-alert-state.py pages on TRANSITIONS only (cross up / worse tier / recovery / <5GB free) with hysteresis in ops.db kv; the daily status is a board line.
  # Restore: cp stability-monitor.sh.bak-alerts-20261028 stability-monitor.sh
  if [ "$DISK_PCT" -gt 90 ]; then DISK_TIER=3
  elif [ "$DISK_PCT" -gt 85 ]; then DISK_TIER=2
  else DISK_TIER=1
  fi
  log "ALERT: Disk ${DISK_PCT}% — running disk relief tier $DISK_TIER (board/transition-paged via disk-alert-state.py; not in the 5-minute ALERTS text)"

  DISK_RELIEF_RAN=0
  DISK_RELIEF_OUT=""
  DISK_FREE_B_BEFORE=$(df -B1 --output=avail / | tail -1 | tr -d ' ')
  if [ -x "$RELIEF_SCRIPT" ]; then
    DISK_RELIEF_OUT=$("$RELIEF_SCRIPT" "$DISK_TIER" --disk 2>&1) || true
    log "DISK RELIEF: $DISK_RELIEF_OUT"
    case "$DISK_RELIEF_OUT" in *"Cooldown active"*) DISK_RELIEF_RAN=0 ;; *"relief:"*) DISK_RELIEF_RAN=1 ;; esac
  fi
  DISK_PCT_AFTER=$(df / | awk 'NR==2 {print $5}' | tr -d '%')
  DISK_FREE_B_AFTER=$(df -B1 --output=avail / | tail -1 | tr -d ' ')
  RELIEF_SENTENCE=$(python3 /root/.openclaw/scripts/disk-relief-message.py "$DISK_TIER" "$DISK_PCT" "$DISK_PCT_AFTER" "$DISK_FREE_B_BEFORE" "$DISK_FREE_B_AFTER" "$DISK_RELIEF_RAN" "$DISK_RELIEF_OUT" 2>/dev/null) \
    || RELIEF_SENTENCE="Auto-relief tier ${DISK_TIER}: result unknown (disk-relief-message.py failed); disk ${DISK_PCT}% used."
fi
# Disk state machine runs on EVERY check (also <=75%, so a recovery is seen). Own try: failure here must not change this monitor's exit code, but it is LOUD in the log.
DISK_STATE_OUT=$(python3 /root/.openclaw/scripts/disk-alert-state.py run --pct "$DISK_PCT" --free-gb "${DISK_FREE_GB:-99}" --relief "${RELIEF_SENTENCE:-}" 2>&1) \
  && log "DISK STATE: $DISK_STATE_OUT" \
  || log "WARN disk-alert-state.py failed: ${DISK_STATE_OUT}. WHY: ops.db kv unreachable or alert_log lib missing. DO THIS: python3 /root/.openclaw/scripts/disk-alert-state.py run --pct ${DISK_PCT} --free-gb ${DISK_FREE_GB:-99} --test (read the error). VERIFY: log shows 'DISK STATE:'."

# Check 8: Tap daemon — standalone check (not gated on gateway recovery)
# Use exact process match to avoid false positives from Claude Code bash wrappers
TAP_RUNNING=$(pgrep -x -f "python3 tap-daemon.py" >/dev/null 2>&1 && echo "yes" || echo "no")
if [ "$TAP_RUNNING" = "no" ]; then
  # Double-check with ps to be certain
  TAP_RUNNING=$(ps aux | grep "[p]ython3 tap-daemon.py" | grep -v grep | wc -l)
  if [ "$TAP_RUNNING" = "0" ]; then
    log "ALERT: Tap daemon is DOWN — auto-restarting"
    start_detached "tap-daemon" python3 tap-daemon.py
    sleep 2
    if pgrep -f "tap-daemon.py" >/dev/null 2>&1; then
      RECOVERED="${RECOVERED}Tap daemon auto-restarted. "
      log "RECOVERED: Tap daemon restarted (PID $(pgrep -f tap-daemon.py | head -1))"
    else
      ALERTS="${ALERTS}Tap daemon DOWN and restart FAILED. "
      log "ALERT: Tap daemon restart failed"
    fi
  fi
fi

# Check 9: host-ops-executor — auto-restart via systemd
# systemd is the source of truth. The old ps-grep probe FAILED under pressure mode
# (fork starvation) and read its own failure as executor-DOWN — restarted a healthy
# service twice on 2026-06-11, killing the in-flight codex task that caused the load.
if ! systemctl is-active openclaw-host-ops.service >/dev/null 2>&1; then
  log "ALERT: host-ops-executor is DOWN (systemd inactive) — auto-restarting"
  systemctl restart openclaw-host-ops.service 2>/dev/null
  sleep 3
  if systemctl is-active openclaw-host-ops.service >/dev/null 2>&1; then
    RECOVERED="${RECOVERED}host-ops-executor auto-restarted via systemd. "
    log "RECOVERED: host-ops-executor restarted"
  else
    ALERTS="${ALERTS}host-ops-executor DOWN and systemd restart FAILED. "
    log "ALERT: host-ops-executor restart failed (systemd status: $(systemctl is-active openclaw-host-ops.service 2>/dev/null))"
  fi
fi

# Check 10: backbone-listener
if ! ps aux | grep "[b]ackbone-listener.py" | grep -qv grep; then
  log "ALERT: backbone-listener is DOWN — auto-restarting"
  start_detached "backbone-listener" python3 backbone-listener.py
  sleep 2
  if ps aux | grep "[b]ackbone-listener.py" | grep -qv grep >/dev/null; then
    RECOVERED="${RECOVERED}backbone-listener auto-restarted. "
    log "RECOVERED: backbone-listener restarted"
  else
    ALERTS="${ALERTS}backbone-listener DOWN and restart FAILED. "
    log "ALERT: backbone-listener restart failed"
  fi
fi

# Check 11: relay-handoff-watcher (systemd-managed — Rule 1: executor systemd only)
if ! systemctl is-active --quiet relay-handoff-watcher; then
  log "ALERT: relay-handoff-watcher is DOWN — restarting via systemd"
  systemctl start relay-handoff-watcher
  sleep 2
  if systemctl is-active --quiet relay-handoff-watcher; then
    RECOVERED="${RECOVERED}relay-handoff-watcher auto-restarted (systemd). "
    log "RECOVERED: relay-handoff-watcher restarted via systemd"
  else
    ALERTS="${ALERTS}relay-handoff-watcher DOWN and systemd restart FAILED. "
    log "ALERT: relay-handoff-watcher systemd restart failed"
  fi
fi

# Check 12: telegram-listener
if ! ps aux | grep "[t]elegram-listener.py" | grep -qv grep; then
  ALERTS="${ALERTS}telegram-listener is DOWN (cron should restart). "
  log "ALERT: telegram-listener down"
fi

# Check 12b: Bridge dev single-owner rule
enforce_bridge_dev_single_owner

# Check 13: Bridge dashboards
# Bridge runs as openclaw-bridge-dev (ports 8082+8083+8084 via BRIDGE_PORTS env)
# NEVER use openclaw-bridge.service (old, single-port — disabled 2026-04-22 after overnight crash-loop)
# Why: two services fighting for port 8082 caused all-night crash-loop + Relay spam
BRIDGE_RESTART_COUNT=0
for SVC in openclaw-bridge-dev; do
  BRIDGE_ACTIVE="yes"
  systemctl is-active --quiet "$SVC" 2>/dev/null || BRIDGE_ACTIVE="no"
  BRIDGE_RESTART_COUNT=$(systemctl show "$SVC" -p NRestarts --value 2>/dev/null || echo 0)
  BRIDGE_RESTART_COUNT=${BRIDGE_RESTART_COUNT:-0}
  PREV_BRIDGE_RESTARTS=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(int(json.load(sys.stdin).get('bridge_restart_count',0)))" 2>/dev/null) || PREV_BRIDGE_RESTARTS=0
  BRIDGE_NEW_RESTARTS=$((BRIDGE_RESTART_COUNT - PREV_BRIDGE_RESTARTS))
  [ "$BRIDGE_NEW_RESTARTS" -lt 0 ] && BRIDGE_NEW_RESTARTS=0

  if [ "$BRIDGE_ACTIVE" = "no" ] || [ "$BRIDGE_NEW_RESTARTS" -gt "$BRIDGE_RESTART_ALERT_DELTA" ]; then
    if [ "$BRIDGE_ACTIVE" = "no" ]; then
      BRIDGE_REASON="${SVC} inactive"
    else
      BRIDGE_REASON="${SVC} restart-loop delta ${BRIDGE_NEW_RESTARTS}"
    fi
    log "ALERT: Bridge heal triggered (${BRIDGE_REASON}; total restarts=${BRIDGE_RESTART_COUNT})"
    mission_now "stability-monitor: Bridge heal triggered (${BRIDGE_REASON})"

    # Try auto-fix: stop the systemd-owned Bridge, kill stale dashboard-api.py
    # port holders across all Bridge ports, then restart the systemd owner.
    systemctl stop "$SVC" 2>/dev/null || true
    sleep 1
    STALE_PIDS=$(fuser 8082/tcp 8083/tcp 8084/tcp 2>/dev/null | tr -s ' ')
    if [ -n "$STALE_PIDS" ]; then
      log "Bridge ports held by stale PID(s): $STALE_PIDS — killing before restart"
      kill -9 $STALE_PIDS 2>/dev/null
      sleep 2
    fi
    # Also ensure old bridge service isn't running (it was disabled but check anyway)
    systemctl stop openclaw-bridge.service 2>/dev/null
    systemctl restart "$SVC" 2>/dev/null
    sleep 3
    if systemctl is-active --quiet "$SVC" 2>/dev/null; then
      RECOVERED="${RECOVERED}Bridge auto-recovered (${BRIDGE_REASON}; stale ports cleared + systemd restart). "
      log "RECOVERY: Bridge auto-recovered (${BRIDGE_REASON})"
      mission_now "stability-monitor: Bridge auto-recovered (${BRIDGE_REASON})"
    else
      ALERTS="${ALERTS}${SVC} is DOWN (auto-restart failed). "
      log "ALERT: ${SVC} down — auto-restart failed"
      mission_now "stability-monitor: Bridge auto-restart failed (${BRIDGE_REASON})"
    fi
  fi
done

# Check 14: Gateway container orphaned agent processes
# Orphaned openclaw/openclaw-agent processes accumulate when agent calls are killed mid-flight.
# They choke the event loop (CPU spikes, ETIMEDOUT on shell spawns, agent calls timeout).
# SAFE approach: only kill agent processes older than 20 MINUTES and NOT the main gateway (PID 8).
# Gateway max agent timeout is 600s (10 min). 20 min = 2x the max — anything alive that long
# with no parent session is definitively orphaned, regardless of CPU usage.
# This does NOT touch high-CPU processes that are young — those are doing legitimate work.
if [ "$CONTAINER_STATUS" = "running" ]; then
  ORPHANS=$(docker compose -f /root/openclaw/docker-compose.yml exec -T openclaw-gateway \
    sh -c "ps -eo pid,etimes,comm 2>/dev/null | awk '\$2 > 1200 && (\$3 == \"openclaw\" || \$3 == \"openclaw-agent\") && \$1 != 8 {print \$1, \$2, \$3}'" 2>/dev/null)
  if [ -n "$ORPHANS" ]; then
    ORPHAN_COUNT=$(echo "$ORPHANS" | wc -l)
    log "ALERT: Found $ORPHAN_COUNT orphaned agent process(es) in gateway (older than 20 min) — killing"
    echo "$ORPHANS" | while read PID AGE COMM; do
      log "  Killing orphan PID=$PID age=${AGE}s ($COMM)"
      docker compose -f /root/openclaw/docker-compose.yml exec -T --user root openclaw-gateway kill "$PID" 2>/dev/null
    done
    RECOVERED="${RECOVERED}Killed $ORPHAN_COUNT orphaned gateway agent processes. "
  fi
fi

# State-change recovery: gateway was down, now running → fire recovery hook ONCE
PREV_GATEWAY=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(json.load(sys.stdin).get('gateway','unknown'))" 2>/dev/null) || PREV_GATEWAY="unknown"
# [#1760 2026-11-04] stability-state.json lives in a uid-1000 (container-writable) dir; this value reached sqlite3 SQL text as root (writefile()/edit() = root RCE). Only docker status words pass (scar:stability-monitor-state-to-code-injection-20261104).
case "$PREV_GATEWAY" in
  created|restarting|running|removing|paused|exited|dead|missing|unknown) ;;
  *) [ -n "$PREV_GATEWAY" ] && log "WARN stability-state.json gateway field held unexpected text (${#PREV_GATEWAY} chars, not shown); treated as unknown. DO THIS: ls -la $STATE_FILE (who wrote it?). VERIFY: next run rewrites it with a docker status word"; PREV_GATEWAY="unknown" ;;
esac
if [ "$CONTAINER_STATUS" = "running" ] && { [ "$GATEWAY_WAS_DOWN_THIS_RUN" = "1" ] || { [ "$PREV_GATEWAY" != "running" ] && [ "$PREV_GATEWAY" != "unknown" ]; }; }; then
  if [ -n "$RECOVERY_SOURCE" ]; then
    log "RECOVERY HOOK: Gateway state changed from $RECOVERY_SOURCE -> running"
    resolve_gateway_downtime_incident "Gateway recovered after status ${RECOVERY_SOURCE}; recovery hook marked the downtime resolved."
  else
    log "RECOVERY HOOK: Gateway state changed from $PREV_GATEWAY -> running"
    resolve_gateway_downtime_incident "Gateway recovered after status ${PREV_GATEWAY}; recovery hook marked the downtime resolved."
  fi

  # 1. Reset stuck in_progress tasks that were dispatched during downtime
  RESET_COUNT=$(sqlite3 /root/.openclaw/ops.db "
    UPDATE tasks SET status='pending', updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
    WHERE status='in_progress'
    AND updated_at < strftime('%Y-%m-%dT%H:%M:%SZ','now', '-5 minutes');
    SELECT changes();
  " 2>/dev/null) || RESET_COUNT=0
  [[ "$RESET_COUNT" =~ ^[0-9]{1,9}$ ]] || RESET_COUNT=0   # [#1760] ops.db is 0666: digits only into SQL text
  [ "$RESET_COUNT" -gt 0 ] && log "RECOVERY: Reset $RESET_COUNT stuck in_progress tasks to pending"

  # 2. Restart tap daemon if down
  if ! pgrep -f "tap-daemon.py" >/dev/null 2>&1; then
    start_detached "tap-daemon" python3 tap-daemon.py
    log "RECOVERY: Restarted tap daemon"
  fi

  # 3. Write recovery event (state-change, not spam — Tactyl pattern)
  sqlite3 /root/.openclaw/ops.db "
    INSERT INTO kv (key, value, updated_at) VALUES ('gateway_recovery_event', json_object(
      'ts', strftime('%Y-%m-%dT%H:%M:%SZ','now'),
      'prev_state', '$(sql_escape "$PREV_GATEWAY")',
      'tasks_reset', $RESET_COUNT
    ), strftime('%Y-%m-%dT%H:%M:%SZ','now'))
    ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at;
  " 2>/dev/null

  RECOVERED="${RECOVERED}Gateway recovered from $PREV_GATEWAY (reset $RESET_COUNT tasks). "
fi

# Update state
TELEGRAM_STATE="up"
DISCORD_STATE="up"
RATE_LIMITED="false"
FAILURES=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(int(json.load(sys.stdin).get('consecutive_failures',0)))" 2>/dev/null) || FAILURES=0

if echo "$ALERTS" | grep -q "Telegram"; then TELEGRAM_STATE="down"; fi
# Discord: a degraded health line alone is 'degraded' (delivery may still work), not 'down'.
# The final 'down' verdict is reconciled after send using the live delivery result (two-signal).
if [ "$DISCORD_HEALTH_DEGRADED" = "1" ]; then DISCORD_STATE="degraded"; fi
if echo "$ALERTS" | grep -q "Rate limit"; then RATE_LIMITED="true"; fi

# [alert-hygiene 2026-10-22] "Consecutive failures: 4477" was a never-resetting count of ONE chronic condition (disk 88%+) presented as
# fresh failures. It does reset when a check runs clean (ALERTS empty); the text now says exactly what it counts and since when.
ALERT_SINCE=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(json.load(sys.stdin).get('alert_since',''))" 2>/dev/null) || ALERT_SINCE=""
# [#1760 2026-11-04] alert_since is container-writable text; it was pasted into python -c source as root (lab PWN_alertsince). Only YYYY-MM-DDTHH:MM:SSZ passes; anything else = empty (count restarts at 1).
if [ -n "$ALERT_SINCE" ] && ! [[ "$ALERT_SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
  log "WARN stability-state.json alert_since held a non-timestamp value (${#ALERT_SINCE} chars, not shown); treated as empty. DO THIS: ls -la $STATE_FILE (who wrote it?). VERIFY: next run rewrites it as YYYY-MM-DDTHH:MM:SSZ or empty"
  ALERT_SINCE=""
fi
if [ -n "$ALERTS" ]; then
  if [ -z "$ALERT_SINCE" ]; then
    FAILURES=1   # old state had no start stamp: the legacy cumulative count (4477+) cannot be dated, so restart the count truthfully
    ALERT_SINCE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  else
    FAILURES=$((FAILURES + 1))
  fi
else
  FAILURES=0
  ALERT_SINCE=""
fi

# [#1760 2026-11-04] Every value reaches python as DATA (environment) under a quoted heredoc: nothing is pasted into python source.
# Old form pasted alert_since/ALERTS into python -c source (root code injection; ALERTS' own 'gateway-memory-watchdog' quotes also broke this write).
SM_GATEWAY="$CONTAINER_STATUS" SM_TELEGRAM="$TELEGRAM_STATE" SM_DISCORD="$DISCORD_STATE" SM_RATE_LIMITED="$RATE_LIMITED" \
SM_NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)" SM_FAILURES="$FAILURES" SM_ALERT_SINCE="$ALERT_SINCE" SM_RESTARTS="$RESTART_COUNT" \
SM_BRIDGE_RESTARTS="$BRIDGE_RESTART_COUNT" SM_ALERTS="$ALERTS" SM_STATE_FILE="$STATE_FILE" python3 -I - <<'PY'
import json, os
e = os.environ
def num(k):
    try:
        return int(e.get(k, '0'))
    except ValueError:
        return 0
state = {
    'gateway': e['SM_GATEWAY'],
    'telegram': e['SM_TELEGRAM'],
    'discord': e['SM_DISCORD'],
    'rate_limited': e['SM_RATE_LIMITED'] == 'true',
    'last_check': e['SM_NOW'],
    'consecutive_failures': num('SM_FAILURES'),
    'alert_since': e['SM_ALERT_SINCE'],
    'restart_count': num('SM_RESTARTS'),
    'bridge_restart_count': num('SM_BRIDGE_RESTARTS')
}
if e['SM_ALERTS']:
    state['last_alert'] = e['SM_NOW']
    state['last_alert_text'] = e['SM_ALERTS']
with open(e['SM_STATE_FILE'], 'w') as f:
    json.dump(state, f, indent=2)
PY

# Helper: send alerts — always sends to Telegram (direct API), Discord only if gateway is up
send_alert() {
  local MSG="$1"
  local ALERT_TYPE="${2:-general}"
  local HOST="${3:-$(hostname)}"

  # ALWAYS send via direct Telegram (no gateway dependency)
  telegram_direct "$MSG" || log "ERROR: Telegram alert delivery failed WHY: telegram_direct returned non-zero for this alert. DO THIS: inspect the preceding telegram_direct ERROR line in ${LOG}. VERIFY: send one labelled repair test after fixing the direct path."

  # If gateway is running, also send rich Discord message with buttons.
  # Capture the send result so callers can PROVE whether Discord delivery actually worked
  # (a "Message ID"/"Sent via Discord" line == accepted). This is signal (b) of the two-signal
  # Discord truth check — it is what lets us distinguish "health line stale" from "bot really down".
  if [ "$CONTAINER_STATUS" = "running" ]; then
    local DC_OUT
    DC_OUT=$(docker compose -f /root/openclaw/docker-compose.yml exec -T openclaw-gateway \
      timeout --signal=TERM --kill-after=5s 25s openclaw message send --channel discord --target "$DISCORD_OPS_ALERTS" \
      --message "$MSG" 2>/dev/null | grep -v "level=warning")
    echo "$DC_OUT" | tail -1
    if echo "$DC_OUT" | grep -qiE "message id|sent via discord|delivered|\"ok\"[[:space:]]*:[[:space:]]*true"; then
      DISCORD_DELIVERY_OK=1
    else
      DISCORD_DELIVERY_OK=0
    fi
  fi
}

# Send alerts (with dedup — only send on state CHANGE or every 30 min for ongoing)
if [ -n "$ALERTS" ]; then
  PREV_ALERT=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(json.load(sys.stdin).get('last_alert_text',''))" 2>/dev/null) || PREV_ALERT=""
  PREV_ALERT_TIME=$(echo "$PREV_STATE" | python3 -c "import json,sys; print(json.load(sys.stdin).get('last_alert',''))" 2>/dev/null) || PREV_ALERT_TIME=""
  MINUTES_SINCE_ALERT=999
  if [ -n "$PREV_ALERT_TIME" ]; then
    # [#1760] last_alert is container-writable: passed as argv DATA, never pasted into python source
    MINUTES_SINCE_ALERT=$(python3 -I - "$PREV_ALERT_TIME" 2>/dev/null <<'PY'
import sys
from datetime import datetime, timezone
try:
    t=datetime.fromisoformat(sys.argv[1].replace('Z','+00:00'))
    print(int((datetime.now(timezone.utc)-t).total_seconds()/60))
except: print(999)
PY
) || MINUTES_SINCE_ALERT=999
  fi
  # Send if: (1) new alert text, (2) first alert, or (3) 30+ min since last send
  # [relayaudit 2026-10-13] OLD rule compared raw text, so volatile numbers (disk %, load avg, MB) made every run "new" => ~35 pages/day for ONE chronic state.
  # NEW: stability-alert-dedupe.py decides per normalized fragment with cooldowns (chronic 6-24h, real state changes 30m). Helper failure => fail OPEN (send).
  # Restore: cp backups/stability-monitor.sh.preedit-relayaudit-20261013 stability-monitor.sh
  SHOULD_SEND="no"
  DEDUPE_VERDICT=$(printf '%s' "$ALERTS" | python3 /root/.openclaw/scripts/stability-alert-dedupe.py decide 2>>"$LOG") || DEDUPE_VERDICT="ERROR"
  case "$DEDUPE_VERDICT" in
    SEND) SHOULD_SEND="yes" ;;
    SUPPRESS) SHOULD_SEND="no" ;;
    *) SHOULD_SEND="yes"; log "WARN stability-alert-dedupe.py failed - failing OPEN (sending). DO THIS: python3 /root/.openclaw/scripts/stability-alert-dedupe.py selftest" ;;
  esac

  if [ "$SHOULD_SEND" = "yes" ]; then
  # Build resource snapshot for context
  MEM_SNAP="RAM: $(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo)MB free"
  SWAP_SNAP=""
  if [ "$(awk '/SwapTotal/ {print $2}' /proc/meminfo)" -gt 0 ] 2>/dev/null; then
    SWAP_SNAP=" | Swap: $(awk '/SwapTotal/ {t=$2} /SwapFree/ {f=$2} END {printf "%d", (t-f)/1024}' /proc/meminfo)MB used"
  fi
  LOAD_SNAP="Load: $(cut -d' ' -f1-3 /proc/loadavg)"
  PRESSURE_SNAP=""
  if [ -f "$PRESSURE_FLAG" ]; then
    PRESSURE_SNAP=" | PRESSURE MODE ACTIVE"
  fi

  MSG="System Alert

${ALERTS}
${MEM_SNAP}${SWAP_SNAP} | ${LOAD_SNAP}${PRESSURE_SNAP}
Checks with an active alert in a row: ${FAILURES} (every 5 min; alerts active since ${ALERT_SINCE:-unknown} UTC, resets when a check is clean)
Checked: $(date -u +%H:%M) UTC"

  send_alert "$MSG" "general" "$(hostname)"
  log "Alert dispatch attempted"
  else
    log "Alert suppressed (normalized fragments inside cooldown - see stability-alert-dedupe.py; failures=$FAILURES)"
  fi
fi

# Two-signal Discord truth reconciliation: now that a live Discord send has (or hasn't) happened,
# reconcile the persisted state. Only declare the bot DOWN when health was degraded AND the live
# delivery failed. If delivery succeeded, the health line was merely stale — keep 'degraded', not 'down'.
# DISCORD_DELIVERY_OK is empty when no send was attempted this run (alert suppressed) — leave 'degraded'.
if [ "$DISCORD_HEALTH_DEGRADED" = "1" ] && [ -n "$DISCORD_DELIVERY_OK" ]; then
  if [ "$DISCORD_DELIVERY_OK" = "1" ]; then
    RECONCILED_DC="degraded"
    log "DISCORD: delivery CONFIRMED working (message accepted) despite degraded health line — connector likely fine, health probe raced (host_under_pressure=${HOST_UNDER_PRESSURE}). NOT declaring bot down."
  else
    RECONCILED_DC="down"
    log "DISCORD: CONFIRMED DOWN — two-signal: health line degraded AND live Discord send returned no message id."
  fi
  python3 -c "
import json
try:
    with open('$STATE_FILE') as f: s = json.load(f)
except Exception:
    s = {}
s['discord'] = '$RECONCILED_DC'
with open('$STATE_FILE', 'w') as f:
    json.dump(s, f, indent=2)
" 2>/dev/null || log "DISCORD: failed to persist reconciled state"
fi

# Send recovery notices
if [ -n "$RECOVERED" ]; then
  MSG="Recovery: ${RECOVERED}
Checked: $(date -u +%H:%M) UTC"

  send_alert "$MSG" "general" "$(hostname)"
  log "Recovery dispatch attempted"
fi

# Quiet when healthy
if [ -z "$ALERTS" ] && [ -z "$RECOVERED" ]; then
  log "OK: All systems healthy"
fi

# Maintenance: keep VS Code expendable for OOM killer (resets on process restart)
for pid in $(pgrep -f "vscode-server" 2>/dev/null); do
  echo 300 > /proc/$pid/oom_score_adj 2>/dev/null
done

# Cron-incident backstop (2026-10-09, trio rule: trigger / paging-backstop / freshness-watch): pages stuck cron-steward states, re-kicks a lost
# trigger, and checks the .path unit is alive. Own try: a failure here must never change this monitor's exit code.
python3 /root/.openclaw/scripts/cron-incident-steward.py watchdog >> "${LOG:-/root/.openclaw/logs/stability-monitor.log}" 2>&1 || log "WARN cron-incident-steward watchdog failed. DO THIS: python3 /root/.openclaw/scripts/cron-incident-steward.py watchdog (read the error). VERIFY: it exits 0"
python3 /root/.openclaw/scripts/board-live.py watchdog >> "${LOG:-/root/.openclaw/logs/stability-monitor.log}" 2>&1 || log "WARN board-live watchdog flagged (see above). DO THIS: python3 /root/.openclaw/scripts/board-live.py stats. VERIFY: rendered_gen == dirty_gen"

# Exit codes: 2=monitoring broken, 0=healthy OR alerts were handled/sent. [alert-signal-cleanup 2026-10-28] "alerts found" used to exit 1, which cron_outcomes recorded as a
# failure on 2281/2281 runs (~290 fake failures/day poisoning every failure metric). Sending an alert is this monitor SUCCEEDING; nonzero now means its own failure only.
# RESULT_LABEL tells cron-wrapper what the exit code MEANS (for agent analysis)
if [ "$CHECK_ERRORS" -gt 0 ]; then
  echo "RESULT_LABEL: monitor_error"
  exit 2
fi
if [ -n "$ALERTS" ]; then
  echo "RESULT_LABEL: alerted"
  exit 0
fi
echo "RESULT_LABEL: healthy"
exit 0
