#!/usr/bin/env bash
# mac_screenshots.sh: the Mac App Store screenshots (MacStoreScreenshots in AppTests/MacWindowTests.swift).
# Usage: scripts/mac_screenshots.sh [output-dir]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; OUT="${1:-$ROOT/docs/store/screenshots/mac}"
export TMPDIR="$ROOT/build/tmp/"; mkdir -p "$OUT" "$TMPDIR" "$ROOT/build/logs"
LOG="$ROOT/build/logs/mac-screenshots.log"
TEST_RUNNER_MAC_SCREENSHOTS=1 xcodebuild test -project "$ROOT/Epistoli.xcodeproj" -scheme EpistoliMac -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$ROOT/build/dd-macs" -only-testing:EpistoliMacTests/MacStoreScreenshots TRANSPORT_KIND=loopback -allowProvisioningUpdates \
  COMPILER_INDEX_STORE_ENABLE=NO >"$LOG" 2>&1 || { grep -E "error:|✘|never happened" "$LOG" | head; exit 1; }
grep "^MACSHOT" "$LOG" | while read -r _ path w h; do cp "$path" "$OUT/"; echo "mac_screenshots: $(basename "$path") ${w}x${h}"; done
