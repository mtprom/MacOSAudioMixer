#!/usr/bin/env bash
# Builds Sound Mixer (app + Control Center extension), installs it to
# ~/Applications and launches it.
#   bash build.sh            build once
#   bash build.sh --watch    build, then rebuild whenever the file .rebuild is touched
# Every build writes build.log (full output) and build.status (OK / FAILED <code>).
# Optional: DEVELOPMENT_TEAM=ABCDE12345 bash build.sh
set -euo pipefail
cd "$(dirname "$0")"

die()  { printf '\n\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }
info() { printf '\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWarning:\033[0m %s\n' "$*"; }

run_build() {
  # 1. Xcode
  if ! xcodebuild -version >/dev/null 2>&1; then
    die "Full Xcode (26 or newer) is required, not just the Command Line Tools.
  Install Xcode from the App Store, then run:
    sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  fi
  info "Using $(xcodebuild -version | head -1)"

  # 2. The Xcode project is checked in; regenerate it if it's missing.
  if [ ! -f SoundMixer.xcodeproj/project.pbxproj ]; then
    info "Generating SoundMixer.xcodeproj"
    python3 tools/genproj.py .
  fi

  # 3. Signing team: env var, else the first "Apple Development" certificate's OU
  TEAM="${DEVELOPMENT_TEAM:-}"
  if [ -z "$TEAM" ]; then
    TEAM="$(security find-certificate -c "Apple Development" -p 2>/dev/null \
            | openssl x509 -noout -subject 2>/dev/null \
            | grep -oE 'OU ?= ?[A-Z0-9]{10}' | grep -oE '[A-Z0-9]{10}$' | head -1 || true)"
  fi
  if [ -n "$TEAM" ]; then
    info "Signing with team $TEAM"
    SIGN_ARGS=(DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates)
  else
    warn "No Apple Development certificate found; signing ad hoc.
    - macOS will ask for the System Audio Recording permission again after every rebuild.
    - The Control Center tile may not load with an ad hoc signature.
    Fix: open Xcode › Settings › Accounts, add your Apple ID (free is fine), then re-run."
    SIGN_ARGS=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
  fi

  # 4. Build
  mkdir -p build
  info "Building (log: build/xcodebuild.log)"
  set +e
  xcodebuild -project SoundMixer.xcodeproj -scheme SoundMixer -configuration Release \
    -derivedDataPath build "${SIGN_ARGS[@]}" build > build/xcodebuild.log 2>&1
  status=$?
  set -e
  if [ $status -ne 0 ]; then
    grep -E "error:|ERROR|Signing|provisioning" build/xcodebuild.log | sort -u | head -40 >&2 || true
    die "Build failed (exit $status). Full log: $(pwd)/build/xcodebuild.log"
  fi
  grep -E "warning:" build/xcodebuild.log | sort -u | head -15 || true

  APP="build/Build/Products/Release/SoundMixer.app"
  [ -d "$APP" ] || die "Build said it succeeded but $APP is missing."

  # 5. Install and launch
  info "Installing to ~/Applications"
  osascript -e 'tell application id "com.local.SoundMixer" to quit' >/dev/null 2>&1 || true
  pkill -x SoundMixer >/dev/null 2>&1 || true
  sleep 1
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/SoundMixer.app"
  ditto "$APP" "$HOME/Applications/SoundMixer.app"

  LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  [ -x "$LSREG" ] && "$LSREG" -f "$HOME/Applications/SoundMixer.app" || true
  APPEX="$HOME/Applications/SoundMixer.app/Contents/PlugIns/SoundMixerControl.appex"
  if [ -d "$APPEX" ]; then
    pluginkit -a "$APPEX" >/dev/null 2>&1 || true
    pluginkit -e use -i com.local.SoundMixer.Control >/dev/null 2>&1 || true
  fi

  info "Launching Sound Mixer"
  open "$HOME/Applications/SoundMixer.app"
  echo 
  echo 'Done.'
  echo ' - Click the speaker icon in the menu bar to open the mixer.'
  echo ' - The first time you change an app'\''s volume, macOS asks for'
  echo '   "System Audio Recording" permission. Allow it, then quit and reopen Sound Mixer.'
  echo ' - Control Center tile: Control Center › Edit Controls › search "Sound Mixer".'
}

build_once() {
  local started status
  started="$(date '+%Y-%m-%d %H:%M:%S')"
  printf 'BUILDING\n%s\n' "$started" > build.status
  set +e
  ( set -e; run_build ) 2>&1 | tee build.log
  status=${PIPESTATUS[0]}
  set -e
  {
    echo
    echo "=== ERRORS ==="
    if [ -f build/xcodebuild.log ]; then grep -E "error:" build/xcodebuild.log | sort -u | head -60 || true; fi
  } >> build.log
  if [ "$status" -eq 0 ]; then
    printf 'OK\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" > build.status
  else
    printf 'FAILED %s\n%s\n' "$status" "$(date '+%Y-%m-%d %H:%M:%S')" > build.status
  fi
  return 0
}

mtime() { stat -f %m "$1" 2>/dev/null || echo 0; }

build_once
if [ "${1:-}" = "--watch" ]; then
  last="$(mtime .rebuild)"
  printf '\n\033[1mWatching for rebuild requests... (Ctrl-C to stop)\033[0m\n'
  while true; do
    sleep 2
    now="$(mtime .rebuild)"
    if [ "$now" != "$last" ]; then
      last="$now"
      printf '\n\033[1m==== Rebuild requested %s ====\033[0m\n' "$(date '+%H:%M:%S')"
      build_once
      printf '\n\033[1mWatching for rebuild requests... (Ctrl-C to stop)\033[0m\n'
    fi
  done
fi
