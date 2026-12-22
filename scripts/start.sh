#!/bin/zsh
# Switch from the official PICO Streaming Service to the isolated optimized copy.
# Original /Applications/PICO Connect.app is launched untouched and connects to the isolated service.
set -euo pipefail

FIX="${PICOFIX_HOME:-$(cd "$(dirname "$0")/.." && pwd)}"
UID_="$(id -u)"
LABEL="com.picoxr.streaming.swan.service.agent"
ORIG_APP="/Applications/PICO Connect.app"
ORIG_SVC="/Library/Application Support/PICO Streaming Service.app"
REGION="CN"
if [[ -f "$ORIG_SVC/Contents/Resources/REGION" ]]; then
  REGION="$(tr -d '[:space:]' < "$ORIG_SVC/Contents/Resources/REGION")"
fi

echo "== PICO Connect Mac Fix: starting =="

# 1) Stop running PICO Connect UI app (if any)
pkill -f "^$ORIG_APP/Contents/MacOS/PICO Connect" 2>/dev/null || true
sleep 1

# 2) Unload the official LaunchAgent (original files remain untouched)
if launchctl print "gui/$UID_/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "gui/$UID_/$LABEL" 2>&1 || true
  sleep 1
fi
if pgrep -f "$ORIG_SVC/Contents/MacOS/ps_server" >/dev/null 2>&1; then
  echo "ERROR: Original ps_server is still running; refusing to start two services." >&2
  echo "       Quit PICO Connect completely and retry." >&2
  exit 1
fi

# 3) Start the isolated service with libpicofix.dylib
mkdir -p "$FIX/state/swan" "$FIX/state/logs"
if [[ -f "$FIX/state/logs/picofix_hook.log" ]]; then
  mv -f "$FIX/state/logs/picofix_hook.log" "$FIX/state/logs/picofix_hook.prev.log"
fi

if ! launchctl bootstrap "gui/$UID_" "$FIX/launchd/$LABEL.plist" 2>&1; then
  echo "launchctl bootstrap failed; starting isolated ps_server in background instead."
  cd "$FIX/state/swan" || exit 1
  nohup env PICO_REGION="$REGION" \
    DYLD_INSERT_LIBRARIES="$FIX/lib/libpicofix.dylib" \
    PICOFIX_LOG="$FIX/state/logs/picofix_hook.log" \
    PICOFIX_VERBOSE=1 \
    PICOFIX_SCK=1 \
    "$FIX/streaming-service/Contents/MacOS/ps_server" \
    >>"$FIX/state/swan/stdout" 2>>"$FIX/state/swan/stderr" &
  echo $! > "$FIX/state/ps_server.pid"
fi

sleep 2
if ! pgrep -f "$FIX/streaming-service/Contents/MacOS/ps_server" >/dev/null 2>&1; then
  echo "ERROR: Isolated ps_server failed to stay alive. Last stderr:" >&2
  tail -n 20 "$FIX/state/swan/stderr" 2>/dev/null || true
  echo "Restoring original service..." >&2
  "$FIX/bin/restore.sh"
  exit 1
fi

echo "Isolated ps_server PID(s): $(pgrep -f "$FIX/streaming-service/Contents/MacOS/ps_server" | tr '\n' ' ')"
echo "-- Hook status --"
tail -n 5 "$FIX/state/logs/picofix_hook.log" 2>/dev/null || true

if grep -q "preflight=0" "$FIX/state/logs/picofix_hook.log" 2>/dev/null; then
  echo ""
  echo "TIP: Screen Recording permission is NOT yet granted for the isolated ps_server."
  echo "     It is running in Metal BGRA->420v fallback mode (~1.2ms conversion, still much faster than original)."
  echo "     To unlock zero-copy ScreenCaptureKit (0.00ms conversion), grant Screen Recording in:"
  echo "     System Settings -> Privacy & Security -> Screen & System Audio Recording"
  echo "     Path: $FIX/streaming-service/Contents/MacOS/ps_server"
  echo "     Then run: launchctl kickstart -k \"gui/$UID_/$LABEL\""
fi

# 4) Open the untouched official PICO Connect.app
# Unset ELECTRON_RUN_AS_NODE in case invoked from Electron-based terminals (VS Code / Cursor / etc.)
if [[ -d "$ORIG_APP" ]]; then
  env -u ELECTRON_RUN_AS_NODE open "$ORIG_APP"
fi

echo ""
echo "== PICO Connect Mac Fix is running =="
echo "   Hook log : $FIX/state/logs/picofix_hook.log"
echo "   Status   : $FIX/bin/status.sh"
echo "   Restore  : $FIX/bin/restore.sh"
