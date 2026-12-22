#!/bin/zsh
# Show current status and recent encoding metrics for PICO Connect Mac Fix.
set -u

FIX="${PICOFIX_HOME:-$(cd "$(dirname "$0")/.." && pwd)}"
HOOK_LOG="$FIX/state/logs/picofix_hook.log"
PS_LOG="$FIX/state/swan/ps_server.log"

echo "== Processes =="
pgrep -fl "$FIX/streaming-service/Contents/MacOS/ps_server" || echo "(isolated ps_server not running)"
pgrep -fl "/Library/Application Support/PICO Streaming Service.app/Contents/MacOS/ps_server" || true
pgrep -fl "/Applications/PICO Connect.app/Contents/MacOS/PICO Connect" || echo "(PICO Connect UI not running)"

echo ""
echo "== Hook Log ($HOOK_LOG) =="
if [[ -f "$HOOK_LOG" ]]; then
  head -n 1 "$HOOK_LOG"
  echo "--- recent PURE_ENC / SWITCH / SCK ---"
  grep -E 'PURE_ENC|SINGLE_VT SWITCH|SCK (420v STARTED|FIRST_FRAME)|FOCUS' "$HOOK_LOG" | tail -n 12 || true
else
  echo "(no hook log yet)"
fi

echo ""
echo "== ps_server encode_failed count (current log) =="
if [[ -f "$PS_LOG" ]]; then
  grep -c 'OnFrame: encode failed' "$PS_LOG" 2>/dev/null || echo 0
else
  echo "(no ps_server.log yet)"
fi
