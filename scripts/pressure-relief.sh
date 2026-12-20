#!/bin/bash
# Pressure Relief System — tiered automated remediation for memory/CPU/disk pressure
# Called by stability-monitor.sh when thresholds are hit
# Tiers: 1=ELEVATED (free up easy stuff), 2=HIGH (defer work, prune harder), 3=CRITICAL (restart services)
#
# Usage: pressure-relief.sh <tier> [--dry-run] [--disk]
#   --disk: run disk-specific relief instead of memory relief
# Flag file: /root/.openclaw/pressure-mode — when present, agent-calling crons should defer

set -uo pipefail

TIER="${1:-1}"
MODE="memory"
DRY_RUN=""
shift || true
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN="--dry-run" ;;
    --disk) MODE="disk" ;;
  esac
done
PRESSURE_FLAG="/root/.openclaw/pressure-mode"
LOG="/root/.openclaw/logs/pressure-relief.log"
COOLDOWN_FILE="/root/.openclaw/.pressure-cooldown"
COOLDOWN_SECONDS=300  # 5 min between relief runs

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [TIER-$TIER] $1" >> "$LOG"; }
act() {
  if [ "$DRY_RUN" = "--dry-run" ]; then
    echo "[DRY-RUN] $1"
    log "DRY-RUN: $1"
  else
    log "ACTION: $1"
  fi
}

# [2026-12-02 deferred #2809] Guarded replacement for blanket `docker container prune -f`.
# A blanket prune destroyed the deliberately-stopped gateway container during a maintenance window (scar pressure-relief-prunes-stopped-gateway-in-maintenance-20261202).
# (1) maintenance hold => skip entirely. Uses gate `status` (exit 0 = ON), NOT `check`: `check` on an EXPIRED flag writes the once-only alert marker and would swallow stability-monitor's alert.
# (2) never remove exited/created containers named ^(openclaw-|knownself); remove the rest one by one.
PROTECT_CONTAINER_RE='^(openclaw-|knownself)'
prune_stopped_containers() {
  local gate_out
  gate_out=$(python3 /root/.openclaw/scripts/maintenance-gate.py status 2>&1) && {
    act "Docker: pruning stopped containers — skipped: maintenance hold ($gate_out)"
    return 0
  }
  local cid cname
  docker ps -a --filter status=exited --filter status=created --format '{{.ID}} {{.Names}}' 2>/dev/null | while read -r cid cname; do
    [ -z "$cid" ] && continue
    if [[ "$cname" =~ $PROTECT_CONTAINER_RE ]]; then
      act "Docker: keeping protected stopped container $cname ($cid)"
      continue
    fi
    act "Docker: removing stopped container $cname ($cid)"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      docker rm "$cid" >/dev/null 2>&1 || true
    fi
  done
}

# Cooldown check — don't thrash relief every 5 min cron cycle
if [ -f "$COOLDOWN_FILE" ] && [ "$DRY_RUN" != "--dry-run" ]; then
  LAST_RUN=$(stat -c %Y "$COOLDOWN_FILE" 2>/dev/null) || LAST_RUN=0
  NOW=$(date +%s)
  ELAPSED=$(( NOW - LAST_RUN ))
  if [ "$ELAPSED" -ge 0 ] && [ "$ELAPSED" -lt "$COOLDOWN_SECONDS" ]; then   # [F 2026-11-04 judge] a future-dated cooldown file (uid-1000 can touch -d) must not suppress relief forever
    log "SKIPPED: Cooldown active (${ELAPSED}s since last run, need ${COOLDOWN_SECONDS}s)"
    echo "Cooldown active — last relief was ${ELAPSED}s ago"
    exit 0
  fi
fi

mem_available_mb() {
  awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo
}

BEFORE=$(mem_available_mb)
log "=== Pressure relief TIER $TIER started === Available: ${BEFORE}MB"
FREED_DESC=""

# ─── MEMORY RELIEF (default mode) ───
if [ "$MODE" = "disk" ]; then
  # Skip memory tiers — jump to disk relief below
  BEFORE=$(mem_available_mb)
  true
elif [ "$TIER" -ge 1 ]; then
  # Drop kernel page cache, dentries, inodes
  act "Dropping kernel caches"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    sync
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
  fi
  FREED_DESC="${FREED_DESC}caches "

  # Reap zombie processes (kill parent to clean up)
  ZOMBIE_PARENTS=$(ps -eo ppid,stat | awk '$2 ~ /Z/ {print $1}' | sort -u)
  if [ -n "$ZOMBIE_PARENTS" ]; then
    ZCOUNT=$(echo "$ZOMBIE_PARENTS" | wc -l)
    act "Reaping $ZCOUNT zombie parent(s)"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      echo "$ZOMBIE_PARENTS" | while read -r ppid; do
        # Don't kill init or critical processes
        [ "$ppid" -le 1 ] && continue
        kill -SIGCHLD "$ppid" 2>/dev/null
      done
    fi
    FREED_DESC="${FREED_DESC}zombies "
  fi

  # Unload any Ollama models sitting in RAM
  LOADED_MODELS=$(OLLAMA_HOST=172.17.0.1:11434 ollama ps 2>/dev/null | tail -n +2 | awk '{print $1}')
  if [ -n "$LOADED_MODELS" ]; then
    act "Unloading Ollama models: $LOADED_MODELS"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      echo "$LOADED_MODELS" | while read -r model; do
        OLLAMA_HOST=172.17.0.1:11434 ollama stop "$model" 2>/dev/null
      done
    fi
    FREED_DESC="${FREED_DESC}ollama "
  fi

  # Clear old temp files (>1 day)
  act "Clearing old /tmp files"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    find /tmp -type f -mtime +1 -not -name 'code-*' -delete 2>/dev/null
  fi
  FREED_DESC="${FREED_DESC}tmp "
fi

# ─── TIER 2: HIGH (<300MB) — defer agent work, prune Docker ───
if [ "$MODE" = "memory" ] && [ "$TIER" -ge 2 ]; then
  # Enable pressure mode — agent-calling crons will check this and defer
  act "Enabling pressure mode flag"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    echo "{\"tier\":$TIER,\"since\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"available_mb\":$BEFORE}" > "$PRESSURE_FLAG"
  fi
  FREED_DESC="${FREED_DESC}pressure-flag "

  # Docker: prune stopped containers and dangling images
  act "Docker prune (stopped containers + dangling images)"
  prune_stopped_containers
  if [ "$DRY_RUN" != "--dry-run" ]; then
    docker image prune -f >/dev/null 2>&1
  fi
  FREED_DESC="${FREED_DESC}docker-prune "

  # Truncate large log files (>10MB) to last 1000 lines
  LARGE_LOGS=$(find /root/.openclaw/logs -name '*.log' -size +10M 2>/dev/null)
  if [ -n "$LARGE_LOGS" ]; then
    act "Truncating large logs"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      echo "$LARGE_LOGS" | while read -r lf; do
        tail -1000 "$lf" > "${lf}.tmp" && mv "${lf}.tmp" "$lf"
      done
    fi
    FREED_DESC="${FREED_DESC}logs "
  fi

  # Docker build cache prune (keep last 5GB)
  act "Pruning Docker build cache (keep 5GB)"
  if [ "$DRY_RUN" != "--dry-run" ]; then
    docker builder prune -f --keep-storage 5g >/dev/null 2>&1
  fi
  FREED_DESC="${FREED_DESC}build-cache "
fi

# ─── TIER 3: CRITICAL (<200MB) — restart bloated services ───
if [ "$MODE" = "memory" ] && [ "$TIER" -ge 3 ]; then
  # Restart gateway if RSS > 500MB — WITH restart loop protection
  # Max 2 restarts per hour. After that, alert-only (no more restarts).
  RESTART_TRACKER="/root/.openclaw/.gw-restart-tracker"
  GW_RSS_KB=$(ps -o rss= -p $(pgrep -f "openclaw-gateway" | head -1) 2>/dev/null) || GW_RSS_KB=0
  GW_RSS_MB=$(( GW_RSS_KB / 1024 ))
  if [ "$GW_RSS_MB" -gt 500 ]; then
    # Count restarts in the last hour
    NOW=$(date +%s)
    HOUR_AGO=$((NOW - 3600))
    RESTART_COUNT=0
    if [ -f "$RESTART_TRACKER" ]; then
      # Each line is a unix timestamp of a restart
      RESTART_COUNT=$(awk -v cutoff="$HOUR_AGO" '$1 > cutoff' "$RESTART_TRACKER" | wc -l)
    fi

    if [ "$RESTART_COUNT" -ge 2 ]; then
      act "RESTART LOOP BLOCKED: Gateway RSS ${GW_RSS_MB}MB but already restarted ${RESTART_COUNT}x in last hour — skipping restart, alert only"
      log "LOOP-PROTECT: Blocked gateway restart ($RESTART_COUNT restarts in last hour). Manual intervention needed."
      FREED_DESC="${FREED_DESC}gw-restart-BLOCKED "
    else
      act "Restarting gateway (RSS: ${GW_RSS_MB}MB > 500MB threshold, ${RESTART_COUNT}/2 restarts this hour)"
      if [ "$DRY_RUN" != "--dry-run" ]; then
        echo "$NOW" >> "$RESTART_TRACKER"
        # Prune tracker entries older than 1 hour
        awk -v cutoff="$HOUR_AGO" '$1 > cutoff' "$RESTART_TRACKER" > "${RESTART_TRACKER}.tmp" && mv "${RESTART_TRACKER}.tmp" "$RESTART_TRACKER"
        /root/.openclaw/scripts/gateway-restart-safe.sh 8561305605 "pressure-relief: RSS ${GW_RSS_MB}MB" --force >/dev/null 2>&1 &
      fi
      FREED_DESC="${FREED_DESC}gw-restart "
    fi
  fi

  # Kill stale VS Code server processes if they exist and are old (>24h)
  STALE_VSCODE=$(find /proc -maxdepth 1 -name '[0-9]*' -exec sh -c '
    p={}; pid=$(basename $p)
    cmdline=$(cat $p/cmdline 2>/dev/null | tr "\0" " ")
    if echo "$cmdline" | grep -q "vscode-server" 2>/dev/null; then
      start=$(stat -c %Y $p 2>/dev/null) || exit
      now=$(date +%s)
      age=$(( now - start ))
      if [ "$age" -gt 86400 ]; then echo "$pid"; fi
    fi
  ' \; 2>/dev/null)
  if [ -n "$STALE_VSCODE" ]; then
    VCOUNT=$(echo "$STALE_VSCODE" | wc -l)
    act "Found $VCOUNT stale VS Code processes (>24h old) — NOT killing (Robert may be connected)"
    log "INFO: Stale VS Code PIDs: $STALE_VSCODE"
    FREED_DESC="${FREED_DESC}vscode-flagged "
  fi
fi

# ─── DISK RELIEF (triggered with --disk flag) ───
if [ "$MODE" = "disk" ]; then
  # [#1796 2026-11-04] Disk relief ran every 5 min (~288/day) at a chronic 82-91% disk, freed ~0 B, and kept vacuuming journald
  # (service evidence lost, e.g. Caddy logs for the Nov 1 outage). Now it runs only on a WORSE tier than its last run, or after 6 h.
  # State is in a root-only dir, never under uid-1000 /root/.openclaw. Rollback: cp -p pressure-relief.sh.bak-1796-20261104 pressure-relief.sh
  DISK_STATE_DIR="${RELIEF_STATE_DIR:-/var/lib/openclaw-relief}"
  DISK_STATE="$DISK_STATE_DIR/disk-last"
  DISK_RERUN_SECONDS=21600
  if [ "$DRY_RUN" != "--dry-run" ]; then
    [[ "$TIER" =~ ^[0-9]$ ]] || { log "REFUSED: disk tier '${TIER:0:8}' is not 0-9"; echo "Disk relief refused: tier must be a digit 1-3 (usage: pressure-relief.sh <tier> --disk)"; exit 2; }
    CUR_PCT=$(df / | awk 'NR==2 {print $5}' | tr -d '%'); [[ "$CUR_PCT" =~ ^[0-9]{1,3}$ ]] || CUR_PCT=100
    LAST_TIER=0; LAST_TS=0; LAST_PCT=$CUR_PCT
    if [ -f "$DISK_STATE" ] && [ ! -L "$DISK_STATE" ]; then
      read -r _lt _ts _lp _rest < <(head -c 64 "$DISK_STATE")
      [[ "${_lt:-}" =~ ^[0-9]$ ]] && [[ "${_ts:-}" =~ ^[0-9]{1,12}$ ]] && { LAST_TIER=$_lt; LAST_TS=$_ts; }
      [[ "${_lp:-}" =~ ^[0-9]{1,3}$ ]] && LAST_PCT=$((10#$_lp))
    fi
    NOW=$(date +%s)
    ELAPSED=$(( NOW - 10#$LAST_TS ))
    # [#1796b 2026-11-04 judge] rerun inside a tier when: usage >= 95%, usage grew >= 3 points since the last run, the tier got worse, 6 h passed, or the clock went backwards (negative elapsed)
    if [ "$TIER" -le "$LAST_TIER" ] && [ "$ELAPSED" -ge 0 ] && [ "$ELAPSED" -lt "$DISK_RERUN_SECONDS" ] \
       && [ "$CUR_PCT" -lt 95 ] && [ "$CUR_PCT" -lt $(( LAST_PCT + 3 )) ]; then
      log "SKIPPED: disk relief tier $TIER already ran ${ELAPSED}s ago at tier $LAST_TIER/${LAST_PCT}% (now ${CUR_PCT}%; reruns on a worse tier, +3 points, >=95%, or after ${DISK_RERUN_SECONDS}s)"
      echo "Cooldown active — disk relief tier $LAST_TIER ran ${ELAPSED}s ago; reruns on a worse tier, +3 points, >=95% or after 6 h"
      exit 0
    fi
    install -d -m 0700 -o root -g root "$DISK_STATE_DIR" 2>/dev/null
    if [ -d "$DISK_STATE_DIR" ] && [ ! -L "$DISK_STATE_DIR" ]; then
      printf '%s %s %s\n' "$TIER" "$NOW" "$CUR_PCT" > "$DISK_STATE.tmp" && mv -f "$DISK_STATE.tmp" "$DISK_STATE" \
        || log "WARN could not record disk relief state in $DISK_STATE_DIR (relief will rerun next cycle). Check: ls -ld $DISK_STATE_DIR"
    fi
  fi
  DISK_BEFORE=$(df / | awk 'NR==2 {print $5}' | tr -d '%')
  DISK_FREE_GB=$(df -BG / | awk 'NR==2 {print $4}' | tr -d 'G')
  log "=== Disk relief TIER $TIER started === ${DISK_BEFORE}% used, ${DISK_FREE_GB}GB free"

  # Disk Tier 1 (>75%): light cleanup
  if [ "$TIER" -ge 1 ]; then
    # Vacuum journald logs to 100MB
    act "Vacuuming journald to 100MB"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      journalctl --vacuum-size=100M >/dev/null 2>&1
    fi
    FREED_DESC="${FREED_DESC}journal "

    # Clear old /tmp files (>3 days)
    act "Clearing /tmp files older than 3 days"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      find /tmp -type f -mtime +3 -not -name 'code-*' -delete 2>/dev/null
    fi
    FREED_DESC="${FREED_DESC}tmp "

    # Truncate log files over 50MB to last 2000 lines
    LARGE_LOGS=$(find /root/.openclaw/logs /var/log -name '*.log' -size +50M 2>/dev/null)
    if [ -n "$LARGE_LOGS" ]; then
      act "Truncating logs over 50MB"
      if [ "$DRY_RUN" != "--dry-run" ]; then
        echo "$LARGE_LOGS" | while read -r lf; do
          tail -2000 "$lf" > "${lf}.tmp" && mv "${lf}.tmp" "$lf"
        done
      fi
      FREED_DESC="${FREED_DESC}logs "
    fi
  fi

  # Disk Tier 2 (>85%): Docker cleanup
  if [ "$TIER" -ge 2 ]; then
    # Prune stopped containers
    prune_stopped_containers

    # Prune dangling images
    act "Docker: pruning dangling images"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      docker image prune -f >/dev/null 2>&1
    fi

    # Prune build cache (keep 5GB)
    act "Docker: pruning build cache (keep 5GB)"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      docker builder prune -f --keep-storage 5g >/dev/null 2>&1
    fi
    FREED_DESC="${FREED_DESC}docker-prune "

    # Remove old backup images (keep only openclaw:local)
    OLD_BACKUP_IMAGES=$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E 'backup|ghcr.io' | grep -v '<none>')
    if [ -n "$OLD_BACKUP_IMAGES" ]; then
      act "Docker: removing old backup/unused images: $OLD_BACKUP_IMAGES"
      if [ "$DRY_RUN" != "--dry-run" ]; then
        echo "$OLD_BACKUP_IMAGES" | while read -r img; do
          docker rmi "$img" >/dev/null 2>&1 || true
        done
      fi
      FREED_DESC="${FREED_DESC}old-images "
    fi
  fi

  # Disk Tier 3 (>90%): aggressive cleanup
  if [ "$TIER" -ge 3 ]; then
    # Remove ALL unused images (not just dangling)
    act "Docker: aggressive prune — removing all unused images"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      # 2026-10-08: this used to be `docker image prune -a -f`, which deleted the 9.8 staging/fallback images (incident, deferred #312).
      # Now: remove unused images one by one but NEVER openclaw:staging-*, openclaw:local*, *rollback*, *pre-update* (upgrade cutover/rollback artifacts).
      PROTECT_RE='^openclaw:(staging-|local)|^knownself-public:|rollback|pre-update|pre-release'
      USED_IDS=$(docker ps -a --format '{{.Image}}' | xargs -r -n1 docker image inspect --format '{{.Id}}' 2>/dev/null | sort -u)
      docker images --format '{{.ID}} {{.Repository}}:{{.Tag}}' | while read -r iid ref; do
        echo "$ref" | grep -Eq "$PROTECT_RE" && continue
        full=$(docker image inspect --format '{{.Id}}' "$iid" 2>/dev/null)
        echo "$USED_IDS" | grep -qx "$full" && continue
        docker rmi "$ref" >/dev/null 2>&1 || true
      done
      docker image prune -f >/dev/null 2>&1
    fi

    # Flush entire build cache
    act "Docker: flushing entire build cache"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      docker builder prune -a -f >/dev/null 2>&1
    fi
    FREED_DESC="${FREED_DESC}aggressive-prune "

    # Vacuum journald to 50MB
    act "Vacuuming journald to 50MB (aggressive)"
    if [ "$DRY_RUN" != "--dry-run" ]; then
      journalctl --vacuum-size=50M >/dev/null 2>&1
    fi
  fi

  if [ "$DRY_RUN" != "--dry-run" ]; then
    DISK_AFTER=$(df / | awk 'NR==2 {print $5}' | tr -d '%')
    DISK_FREE_AFTER=$(df -BG / | awk 'NR==2 {print $4}' | tr -d 'G')
    log "=== Disk relief complete === Before: ${DISK_BEFORE}% After: ${DISK_AFTER}% Free: ${DISK_FREE_GB}GB -> ${DISK_FREE_AFTER}GB Actions: ${FREED_DESC}"
    echo "Disk tier $TIER relief: ${DISK_BEFORE}% -> ${DISK_AFTER}% (${DISK_FREE_GB}GB -> ${DISK_FREE_AFTER}GB free). Actions: ${FREED_DESC}"
  else
    echo "Disk dry run complete. Would run: ${FREED_DESC}"
  fi
  exit 0
fi

# ─── Post-relief: measure memory results (memory mode only) ───
if [ "$MODE" = "memory" ]; then
  if [ "$DRY_RUN" != "--dry-run" ]; then
    touch "$COOLDOWN_FILE"
    AFTER=$(mem_available_mb)
    GAINED=$(( AFTER - BEFORE ))
    log "=== Relief complete === Before: ${BEFORE}MB After: ${AFTER}MB Gained: ${GAINED}MB Actions: ${FREED_DESC}"
    echo "Tier $TIER relief: ${BEFORE}MB -> ${AFTER}MB (+${GAINED}MB). Actions: ${FREED_DESC}"
  else
    echo "Dry run complete. Would run: ${FREED_DESC}"
  fi
fi

exit 0
