#!/bin/zsh
# Restore official PICO Connect and remove the isolated PICO-Connect-Fix directory.
set -euo pipefail

FIX="${PICOFIX_HOME:-$(cd "$(dirname "$0")/.." && pwd)}"

echo "== Uninstalling PICO Connect Mac Fix from $FIX =="
if [[ -x "$FIX/bin/restore.sh" ]]; then
  "$FIX/bin/restore.sh" || true
fi

if [[ -d "$FIX" ]]; then
  rm -rf "$FIX"
  echo "Removed $FIX"
else
  echo "Nothing to remove at $FIX"
fi
echo "== Uninstall complete. =="
