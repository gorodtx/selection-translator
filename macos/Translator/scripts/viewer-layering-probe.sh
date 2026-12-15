#!/bin/bash
# Cross-process WindowServer regression. Run on an unlocked desktop:
#   macos/Translator/scripts/viewer-layering-probe.sh NEW_LOG_DIR
set -euo pipefail
out=${1:?pass a new output directory for the probe logs}
mkdir "$out"
out=$(cd "$out" && pwd)
cd "$(dirname "$0")/../../.."
pkg=macos/Translator
tmp=$(mktemp -d /private/tmp/tr-viewer.XXXXXX)
source_pid=""
backend_pid=""
cleanup() {
  if [[ -n "$source_pid" ]]; then kill "$source_pid" 2>/dev/null || true; fi
  if [[ -n "$backend_pid" ]]; then kill "$backend_pid" 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
swift build --package-path "$pkg" --jobs 3 >"$out/build.log" 2>&1
probe="$tmp/Probe.app"
fixture="$tmp/Viewer.app"
mkdir -p "$fixture/Contents/MacOS" "$probe/Contents/MacOS"
swiftc "$pkg/scripts/viewer-layering-fixture.swift" -o "$fixture/Contents/MacOS/Viewer"
plutil -create xml1 "$fixture/Contents/Info.plist"
plutil -insert CFBundleExecutable -string Viewer "$fixture/Contents/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$fixture/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string "test.translator.viewer.$$" "$fixture/Contents/Info.plist"
codesign --sign - "$fixture"
cp "$pkg/.build/debug/Translator" "$probe/Contents/MacOS/Translator"
cp "$pkg/Resources/Info.plist" "$probe/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "test.translator.probe.$$" "$probe/Contents/Info.plist"
codesign --force --sign - "$probe"

export TRANSLATOR_SOCKET_PATH="$tmp/b.sock" TRANSLATOR_DEFAULTS_SUITE="Translator.ViewerProbe.$$"
uv run --frozen python "$pkg/scripts/mock_backend.py" --socket "$TRANSLATOR_SOCKET_PATH" >"$out/backend.log" 2>&1 &
backend_pid=$!
for ((i=0; i<100; i++)); do [[ -S "$TRANSLATOR_SOCKET_PATH" ]] && break; sleep .1; done
[[ -S "$TRANSLATOR_SOCKET_PATH" ]]
export TRANSLATOR_DEBUG_SNAPSHOT_SCENES=viewer-layering TRANSLATOR_DEBUG_APPEARANCE=light
for level in 0 3 101 102; do
  receipt="$tmp/window-$level"
  open -n "$fixture" --stdout "$receipt" --args "$level"
  for ((i=0; i<100; i++)); do [[ -s "$receipt" ]] && break; sleep .1; done
  read -r source_pid TRANSLATOR_DEBUG_VIEWER_WINDOW < "$receipt"
  export TRANSLATOR_DEBUG_VIEWER_WINDOW
  log="$out/level-$level.log"
  TRANSLATOR_DEBUG_SNAPSHOT="$tmp/scene" "$probe/Contents/MacOS/Translator" >"$log" 2>&1
  kill "$source_pid"
  source_pid=""
  grep 'PROBE viewer-' "$log"
  grep -Fq '[snapshot] done' "$log"
  if grep -Eq 'PROBE [^ ]+ (FAIL|SKIP)' "$log"; then exit 1; fi
done
