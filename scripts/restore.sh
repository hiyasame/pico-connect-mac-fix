#!/bin/zsh
# Stop the isolated fix and re-register PICO's untouched original streaming service.
set -euo pipefail

FIX="${PICOFIX_HOME:-$(cd "$(dirname "$0")/.." && pwd)}"
UID_="$(id -u)"
LABEL="com.picoxr.streaming.swan.service.agent"
ORIG_APP="/Applications/PICO Connect.app"
ORIG_SVC="/Library/Application Support/PICO Streaming Service.app"

echo "== Restoring original PICO Connect =="

pkill -f "^$ORIG_APP/Contents/MacOS/PICO Connect" 2>/dev/null || true
if [[ -f "$FIX/state/ps_server.pid" ]]; then
  kill "$(cat "$FIX/state/ps_server.pid")" 2>/dev/null || true
  rm -f "$FIX/state/ps_server.pid"
fi
pkill -f "$FIX/streaming-service/Contents/MacOS/ps_server" 2>/dev/null || true
sleep 1

if launchctl print "gui/$UID_/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "gui/$UID_/$LABEL" 2>/dev/null || true
  sleep 1
fi

LAUNCHER="$ORIG_SVC/Contents/MacOS/ps_service_launcher"
if [[ -x "$LAUNCHER" ]]; then
  "$LAUNCHER" register 2>&1 | tail -n 3 || true
  sleep 2
fi

if launchctl print "gui/$UID_/$LABEL" >/dev/null 2>&1; then
  echo "Original LaunchAgent is loaded and active."
else
  echo "WARN: Could not re-register automatically."
  echo "      Try opening PICO Connect or running:"
  echo "      \"$LAUNCHER\" register"
fi

if [[ -d "$ORIG_APP" ]]; then
  env -u ELECTRON_RUN_AS_NODE open "$ORIG_APP" 2>/dev/null || true
fi

echo "== Done. Original app and streaming service were never modified. =="
