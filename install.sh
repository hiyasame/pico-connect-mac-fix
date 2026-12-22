#!/bin/zsh
# One-click isolated installer for PICO Connect Mac Fix.
#
# - Builds libpicofix.dylib locally from open-source src/picofix.m
# - Clones ONLY PICO Streaming Service.app (~27 MB) into ~/Applications/PICO-Connect-Fix/
# - Ad-hoc signs the cloned ps_server (no hardened runtime) so DYLD_INSERT_LIBRARIES works
# - NEVER modifies /Applications/PICO Connect.app or /Library/Application Support/PICO Streaming Service.app
# - Preserves Screen Recording permission across upgrades by skipping ps_server re-copy if version matches
#
# Usage:
#   ./install.sh              # Build, install isolated copy, and start
#   ./install.sh --no-start   # Build and install without starting
#   ./install.sh --force      # Force re-clone & re-sign ps_server (may require re-granting Screen Recording)
#   ./install.sh --build-only # Only compile build/libpicofix.dylib
#   ./install.sh --dry-run    # Print plan without modifying anything

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
FIX_HOME="${PICOFIX_HOME:-$HOME/Applications/PICO-Connect-Fix}"
ORIG_APP="/Applications/PICO Connect.app"
ORIG_SVC="/Library/Application Support/PICO Streaming Service.app"
LABEL="com.picoxr.streaming.swan.service.agent"

DO_START=1
FORCE_RECLONE=0
BUILD_ONLY=0
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    --no-start)   DO_START=0 ;;
    --force)      FORCE_RECLONE=1 ;;
    --build-only) BUILD_ONLY=1 ;;
    --dry-run)    DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $arg (use --help for usage)" >&2
      exit 1
      ;;
  esac
done

echo "== PICO Connect Mac Fix installer =="

# 1) Pre-flight checks
ARCH="$(uname -m)"
OS_VER="$(sw_vers -productVersion)"
echo "System: macOS $OS_VER ($ARCH)"
if [[ "$ARCH" != "arm64" ]]; then
  echo "WARN: This fix is tuned and verified on Apple Silicon (arm64). Detected: $ARCH"
fi

if ! xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1 || ! xcrun -f clang >/dev/null 2>&1; then
  echo "ERROR: Xcode Command Line Tools are required to compile libpicofix.dylib." >&2
  echo "       Run: xcode-select --install" >&2
  exit 1
fi

if [[ "$BUILD_ONLY" -eq 0 ]]; then
  if [[ ! -d "$ORIG_APP" ]]; then
    echo "ERROR: PICO Connect.app not found at $ORIG_APP" >&2
    exit 1
  fi
  if [[ ! -d "$ORIG_SVC" ]]; then
    echo "ERROR: PICO Streaming Service.app not found at $ORIG_SVC" >&2
    exit 1
  fi
  APP_VER="$(defaults read "$ORIG_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo unknown)"
  SVC_VER="$(defaults read "$ORIG_SVC/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo unknown)"
  REGION="CN"
  if [[ -f "$ORIG_SVC/Contents/Resources/REGION" ]]; then
    REGION="$(tr -d '[:space:]' < "$ORIG_SVC/Contents/Resources/REGION")"
  fi
  echo "Detected: PICO Connect $APP_VER | PICO Streaming Service $SVC_VER | REGION=$REGION"
  if [[ "$APP_VER" != "20.7.5" || "$SVC_VER" != "2.5.7.5" ]]; then
    echo "WARN: This release is ONLY verified on PICO Connect 20.7.5 / ps_server 2.5.7.5."
    echo "      Detected $APP_VER / $SVC_VER — proceeding, but compatibility is not guaranteed."
  fi
  echo "Install target: $FIX_HOME"
  echo "Originals will NOT be modified."
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] Would compile src/picofix.m -> build/libpicofix.dylib"
  if [[ "$BUILD_ONLY" -eq 0 ]]; then
    echo "[dry-run] Would clone $ORIG_SVC -> $FIX_HOME/streaming-service (if missing or --force)"
    echo "[dry-run] Would install wrapper, launchd plist, and scripts under $FIX_HOME/"
    [[ "$DO_START" -eq 1 ]] && echo "[dry-run] Would run $FIX_HOME/bin/start.sh"
  fi
  exit 0
fi

# 2) Compile libpicofix.dylib from source
echo "-- Compiling libpicofix.dylib --"
make -C "$REPO_DIR" clean all ARCH="$ARCH"
if [[ "$BUILD_ONLY" -eq 1 ]]; then
  echo "Built: $REPO_DIR/build/libpicofix.dylib"
  exit 0
fi

# 3) Prepare isolated workspace
mkdir -p "$FIX_HOME/lib" "$FIX_HOME/bin" "$FIX_HOME/launchd" "$FIX_HOME/state/swan" "$FIX_HOME/state/logs" "$FIX_HOME/original-backup"

# Record original ps_server SHA-256 once for verification
if [[ ! -f "$FIX_HOME/original-backup/ps_server.sha256" ]]; then
  shasum -a 256 "$ORIG_SVC/Contents/MacOS/ps_server" > "$FIX_HOME/original-backup/ps_server.sha256"
fi

# 4) Clone & ad-hoc sign isolated streaming service (skip if already matching version to keep TCC permission!)
CLONED_SVC="$FIX_HOME/streaming-service"
CLONED_VER=""
if [[ -f "$CLONED_SVC/Contents/Info.plist" ]]; then
  CLONED_VER="$(defaults read "$CLONED_SVC/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "")"
fi

NEED_CLONE=0
if [[ ! -x "$CLONED_SVC/Contents/MacOS/ps_server" ]]; then
  NEED_CLONE=1
elif [[ "$FORCE_RECLONE" -eq 1 ]]; then
  NEED_CLONE=1
elif [[ "$CLONED_VER" != "$SVC_VER" ]]; then
  echo "PICO Streaming Service updated ($CLONED_VER -> $SVC_VER); re-cloning isolated copy."
  NEED_CLONE=1
fi

if [[ "$NEED_CLONE" -eq 1 ]]; then
  echo "-- Cloning PICO Streaming Service.app (~27 MB) --"
  rm -rf "$CLONED_SVC"
  cp -a "$ORIG_SVC" "$CLONED_SVC"
  echo "-- Ad-hoc signing isolated ps_server (for DYLD_INSERT_LIBRARIES) --"
  # Only sign ps_server itself (keeps the rest of the bundle intact, originals untouched)
  codesign -f -s - "$CLONED_SVC/Contents/MacOS/ps_server"
  echo "NOTE: After first install, if you want zero-copy ScreenCaptureKit (0.00 ms conversion),"
  echo "      enable Screen Recording for:"
  echo "      $CLONED_SVC/Contents/MacOS/ps_server"
else
  echo "-- Keeping existing isolated ps_server ($CLONED_VER) to preserve its CDHash & TCC permission --"
fi

# 5) Install dylib (back up previous one if present)
if [[ -f "$FIX_HOME/lib/libpicofix.dylib" ]]; then
  cp -f "$FIX_HOME/lib/libpicofix.dylib" "$FIX_HOME/lib/libpicofix.dylib.prev"
fi
cp -f "$REPO_DIR/build/libpicofix.dylib" "$FIX_HOME/lib/libpicofix.dylib"
chmod 755 "$FIX_HOME/lib/libpicofix.dylib"

# 6) Install wrapper script (preserves user overrides if wrapper.env exists)
WRAP="$CLONED_SVC/Contents/Resources/ps_server_wrapper_fix.sh"
cat > "$WRAP" <<EOF
#!/bin/zsh
FIX="$FIX_HOME"
cd "\$FIX/state/swan" || exit 1
export PICO_REGION="$REGION"
export DYLD_INSERT_LIBRARIES="\$FIX/lib/libpicofix.dylib"
export PICOFIX_LOG="\$FIX/state/logs/picofix_hook.log"
export PICOFIX_VERBOSE=1
export PICOFIX_SCK=1
# Optional user overrides (e.g., PICOFIX_MAX_AVG_KBPS=80000, PICOFIX_SCK=0)
if [[ -f "\$FIX/wrapper.env" ]]; then
  source "\$FIX/wrapper.env"
fi
exec "\$FIX/streaming-service/Contents/MacOS/ps_server" 1>>"\$FIX/state/swan/stdout" 2>>"\$FIX/state/swan/stderr"
EOF
chmod 755 "$WRAP"

# 7) Install user-level LaunchAgent plist (same label lets official PICO Connect.app talk to it)
cat > "$FIX_HOME/launchd/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/zsh</string>
		<string>$WRAP</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
</dict>
</plist>
EOF

# 8) Install management scripts
cp -f "$REPO_DIR/scripts/start.sh"     "$FIX_HOME/bin/start.sh"
cp -f "$REPO_DIR/scripts/restore.sh"   "$FIX_HOME/bin/restore.sh"
cp -f "$REPO_DIR/scripts/status.sh"    "$FIX_HOME/bin/status.sh"
cp -f "$REPO_DIR/scripts/uninstall.sh" "$FIX_HOME/bin/uninstall.sh"
cp -f "$REPO_DIR/scripts/check-env.sh" "$FIX_HOME/bin/check-env.sh"
chmod 755 "$FIX_HOME/bin/"*.sh

echo "== Installed successfully to $FIX_HOME =="
echo "   Start / Switch to Fix : $FIX_HOME/bin/start.sh"
echo "   Status                : $FIX_HOME/bin/status.sh"
echo "   Restore Official      : $FIX_HOME/bin/restore.sh"
echo "   Uninstall             : $FIX_HOME/bin/uninstall.sh"

if [[ "$DO_START" -eq 1 ]]; then
  echo ""
  "$FIX_HOME/bin/start.sh"
fi
