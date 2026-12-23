#!/usr/bin/env bash
# upgrade_test.sh: installs the last App Store version (git ref, default the 1.0.0 (7) commit) on a
# simulator, lets it make a key, contacts and chats, installs this version over it, and checks that
# the fingerprint and chats are the same (UITests/UpgradeCheck.swift).
# Usage: scripts/upgrade_test.sh <simulator udid> [device set folder] [git ref]
set -euo pipefail
SIM="${1:?simulator udid}"; SET="${2:-}"; REF="${3:-6336b3d}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; OLD="$ROOT/build/old"; RECORD="$ROOT/build/logs/upgrade-record.txt"
mkdir -p "$OLD" "$ROOT/build/logs"; rm -f "$RECORD"
export TMPDIR="$ROOT/build/tmp/"; mkdir -p "$TMPDIR"
simctl() { if [[ -n "$SET" ]]; then xcrun simctl --set "$SET" "$@"; else xcrun simctl "$@"; fi; }
git -C "$ROOT" archive "$REF" | tar -x -C "$OLD"
ln -sfn "$ROOT/Vendor" "$OLD/Vendor"
cp "$ROOT/UITests/UpgradeCheck.swift" "$OLD/UITests/"
(cd "$OLD" && xcodegen generate >/dev/null)
run() { # <project folder> <derived data> <seed>
  TEST_RUNNER_UPGRADE_RECORD="$RECORD" TEST_RUNNER_UPGRADE_SEED="$3" xcodebuild test -project "$1/Epistoli.xcodeproj" -scheme EpistoliScreenshots \
    -destination "platform=iOS Simulator,id=$SIM" ${SET:+-DVTSimulatorSetLocation="$SET"} -derivedDataPath "$2" -only-testing:EpistoliUITests/UpgradeCheck \
    TRANSPORT_KIND=loopback CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS= COMPILER_INDEX_STORE_ENABLE=NO \
    >"$ROOT/build/logs/upgrade-$3.log" 2>&1 || { grep -E "error:" "$ROOT/build/logs/upgrade-$3.log" | sort -u | head; exit 1; }
}
version() { plutil -extract CFBundleShortVersionString raw "$(simctl get_app_container "$SIM" com.meltemiapps.epistoli)/Info.plist"; }
simctl boot "$SIM" 2>/dev/null || true
simctl bootstatus "$SIM" >/dev/null
simctl uninstall "$SIM" com.meltemiapps.epistoli 2>/dev/null || true
run "$OLD" "$ROOT/build/dd-old" YES;  echo "upgrade_test: $(version) made its data"
run "$ROOT" "$ROOT/build/dd-iost" NO; echo "upgrade_test: $(version) shows the same:"; cat "$RECORD"; echo
