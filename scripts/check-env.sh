#!/bin/zsh
# Read-only environment check for PICO Connect Mac Fix.
set -u

ORIG_APP="/Applications/PICO Connect.app"
ORIG_SVC="/Library/Application Support/PICO Streaming Service.app"
FIX="${PICOFIX_HOME:-$HOME/Applications/PICO-Connect-Fix}"

echo "== Environment Check =="
echo "macOS       : $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "Architecture: $(uname -m)"
echo "Chip        : $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
echo "Memory      : $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
echo "Xcode SDK   : $(xcrun --sdk macosx --show-sdk-path 2>/dev/null || echo MISSING)"
echo "clang       : $(xcrun -f clang 2>/dev/null || echo MISSING)"
echo "PICO App    : $(defaults read "$ORIG_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo 'NOT FOUND')"
echo "PICO Service: $(defaults read "$ORIG_SVC/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo 'NOT FOUND')"
echo "PICO Region : $(tr -d '[:space:]' < "$ORIG_SVC/Contents/Resources/REGION" 2>/dev/null || echo unknown)"
echo "Fix Home    : $FIX ($( [[ -d "$FIX" ]] && echo 'installed' || echo 'not installed' ))"
if [[ -x "$FIX/streaming-service/Contents/MacOS/ps_server" ]]; then
  echo "Fix CDHash  : $(codesign -dvvv "$FIX/streaming-service/Contents/MacOS/ps_server" 2>&1 | awk -F= '/^CDHash=/{print $2}')"
fi
