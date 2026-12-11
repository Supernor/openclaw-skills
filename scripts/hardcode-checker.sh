#!/usr/bin/env bash
# hardcode-checker.sh — Scan cron scripts for hardcoded data that should be dynamic
# Run weekly or on-demand. Charts findings for Captain to address.
set -eo pipefail

SCRIPTS_DIR="/root/.openclaw/scripts"
WORKSPACE_BASE="/root/.openclaw"
LOG="/root/.openclaw/logs/hardcode-checker.log"
FINDINGS=()

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $1" | tee -a "$LOG"; }
log "Hardcode checker starting"

# 1. Dynamic agent list (source of truth)
LIVE_AGENTS=$(docker compose -f /root/openclaw/docker-compose.yml exec -T openclaw-gateway cat /home/node/.openclaw/openclaw.json 2>/dev/null | python3 -c "import sys,json; print(' '.join(a['id'] for a in (lambda ag: [dict(v,id=k) for k,v in ag.get('entries',{}).items()] or ag.get('list',[]))(json.load(sys.stdin).get('agents',{}))))" 2>/dev/null || echo "")
LIVE_COUNT=$(echo "$LIVE_AGENTS" | wc -w)
log "Live agents ($LIVE_COUNT): $LIVE_AGENTS"

# 2. Scan scripts for hardcoded agent arrays
for f in "$SCRIPTS_DIR"/*.sh "$SCRIPTS_DIR"/*.py; do
  [ -f "$f" ] || continue
  base=$(basename "$f")

  # Check for hardcoded AGENTS= arrays (bash)
  hardcoded=$(grep -n 'AGENTS=(' "$f" 2>/dev/null | grep -v "Dynamic\|dynamic\|openclaw.json\|fallback" || true)
  if [ -n "$hardcoded" ]; then
    FINDINGS+=("HARDCODED_AGENTS|$base|$hardcoded")
    log "  FOUND hardcoded AGENTS in $base: $hardcoded"
  fi

  # Check for old tool names
  old_tools=$(grep -n "memory_store\|memory_recall\|gemini-3-pro[^-]" "$f" 2>/dev/null || true)
  if [ -n "$old_tools" ]; then
    FINDINGS+=("STALE_TOOL_NAME|$base|$old_tools")
    log "  FOUND stale tool name in $base"
  fi

  # Check for the timestamp-format string-compare bug (engine.py scar #7 class).
  # ops.db timestamps are stored T-format+Z (2026-06-05T14:01:53Z); comparing such a column
  # (< > <= >=) to datetime('now',...) — which returns SPACE-format — makes the char-10 separator
  # ('T' 0x54 vs ' ' 0x20) decide same-day comparisons, so the window is wrong (over/under-includes
  # today's rows). FIX that PASSES this check: use strftime('%Y-%m-%dT%H:%M:%SZ','now',...) as the
  # boundary, OR REPLACE-normalize the column. (value-writes col=datetime('now') are not flagged.)
  # Identifier-based (grep -P): flag a BARE column compared to datetime('now'), but NOT a normalized
  # left side (REPLACE(...)/datetime(...) end in ')', excluded by the lookbehind) — those are correct.
  ts_bug=$(grep -nP "(?<![A-Za-z0-9_)])[A-Za-z_][A-Za-z0-9_.]*[ \t]*[<>]=?[ \t]*datetime\([ \t]*.now" "$f" 2>/dev/null || true)
  if [ -n "$ts_bug" ]; then
    FINDINGS+=("TIMESTAMP_FORMAT_COMPARE|$base|$ts_bug")
    log "  FOUND timestamp-format string-compare bug in $base (use strftime T-format boundary): $ts_bug"
  fi
done

# 3. Scan workspace TOOLS.md for old tool names
for ws in "$WORKSPACE_BASE"/workspace*/TOOLS.md; do
  [ -f "$ws" ] || continue
  base=$(echo "$ws" | sed "s|$WORKSPACE_BASE/||")
  old_refs=$(grep -n "memory_store\|memory_recall\|gemini-3-pro[^-]" "$ws" 2>/dev/null || true)
  if [ -n "$old_refs" ]; then
    FINDINGS+=("STALE_WORKSPACE_REF|$base|$old_refs")
    log "  FOUND stale reference in $base"
  fi
done

# 4. Check agent coverage in session-maintenance
SM_AGENTS=$(grep -oP "(?<=AGENTS_JSON=).*" "$SCRIPTS_DIR/session-maintenance.sh" 2>/dev/null | head -1 || echo "dynamic")
if echo "$SM_AGENTS" | grep -q "relay.*main.*spec"; then
  # Has fallback list — check if it covers all live agents
  for agent in $LIVE_AGENTS; do
    if ! echo "$SM_AGENTS" | grep -q "$agent"; then
      FINDINGS+=("MISSING_AGENT|session-maintenance.sh|Agent $agent not in fallback list")
      log "  MISSING $agent from session-maintenance fallback"
    fi
  done
fi

# 5. Summary
TOTAL=${#FINDINGS[@]}
log "Scan complete: $TOTAL findings"

if [ "$TOTAL" -gt 0 ]; then
  SUMMARY="Hardcode checker $(date +%Y-%m-%d): $TOTAL findings."
  for f in "${FINDINGS[@]}"; do
    IFS='|' read -r type file detail <<< "$f"
    SUMMARY="$SUMMARY $type in $file."
  done

  # Chart it (if chart tool available)
  bash "$SCRIPTS_DIR/chart-handler.sh" add \
    "hardcode-check-$(date +%Y-%m-%d)" \
    "$SUMMARY Intent: coherent. Discovered: $(date +%Y-%m-%d)." \
    issue 0.7 2>/dev/null || log "Chart write failed (non-blocking)"

  log "Charted $TOTAL findings"
else
  log "All clean — no hardcoded data found"
fi
