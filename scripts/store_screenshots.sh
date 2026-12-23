#!/usr/bin/env bash
# store_screenshots.sh: the seven App Store screenshots (UITests/StoreScreenshots.swift) on one
# existing simulator, with the fictional demo data (App/Sources/DemoData.swift, Debug builds only).
#
# Usage: scripts/store_screenshots.sh "<simulator name>" <output-dir> <width>x<height> [device set folder]
#   e.g. scripts/store_screenshots.sh "iPhone 17 Pro Max" docs/store/screenshots/iphone 1320x2868
#        scripts/store_screenshots.sh "iPad Pro 13-inch (M5)" docs/store/screenshots/ipad 2064x2752
# Refuses to start while any simulator is running, boots only this one and shuts only it down at
# the end. It never creates a simulator. The build, result bundle and log stay under build/store-screenshots/.
set -euo pipefail

NAME="${1:?usage: scripts/store_screenshots.sh <simulator name> <output-dir> <WxH>}"
OUT="${2:?output dir}"
SIZE="${3:?expected size, e.g. 1320x2868}"
SET="${4:-}"
simctl() { if [[ -n "$SET" ]]; then xcrun simctl --set "$SET" "$@"; else xcrun simctl "$@"; fi; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_ID="com.meltemiapps.epistoli"
RUNNER_ID="com.meltemiapps.epistoli.uitests.xctrunner"
WORK="$ROOT/build/store-screenshots/$(echo "$NAME" | tr -c 'A-Za-z0-9\n' '-')-$(date +%Y%m%d-%H%M%S)"
BUILD="$ROOT/build/store-screenshots/DerivedData"
mkdir -p "$WORK" "$OUT"

SIM="$(simctl list devices available -j | python3 -I -c '
import json, sys
name = sys.argv[1]
for devs in json.load(sys.stdin)["devices"].values():
    for d in devs:
        if d["name"] == name:
            print(d["udid"]); sys.exit()' "$NAME")"
[[ -n "$SIM" ]] || { echo "store_screenshots: no simulator named \"$NAME\" (this script doesn't create one)"; exit 1; }

# One simulator at a time, and never someone else's: refuse to start while any simulator is booted
# or another xcodebuild targets this one (another session may be testing on it). Only this device
# is shut down afterwards.
if pgrep -fl xcodebuild | grep -q -- "$SIM"; then
  echo "store_screenshots: another xcodebuild is using \"$NAME\"; try again when it has finished"; exit 1
fi
if simctl list devices | grep -q -E "\((Booted|Booting|Shutting Down)\)"; then
  echo "store_screenshots: a simulator is already running; shut it down (or wait for whoever uses it) first"
  simctl list devices | grep -E "\((Booted|Booting|Shutting Down)\)"; exit 1
fi
trap 'simctl shutdown "$SIM" 2>/dev/null || true' EXIT
simctl bootstatus "$SIM" -b >/dev/null
simctl status_bar "$SIM" override --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
echo "store_screenshots: $NAME booted"

cd "$ROOT"
xcodebuild build-for-testing -project Epistoli.xcodeproj -scheme EpistoliScreenshots \
  -destination "id=$SIM" ${SET:+-DVTSimulatorSetLocation="$SET"} -derivedDataPath "$BUILD" \
  TRANSPORT_KIND=loopback CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet \
  >"$WORK/build.log" 2>&1 || { tail -30 "$WORK/build.log"; exit 1; }

# Other apps on this simulator (e.g. another project's) are closed, not uninstalled: one left in
# front adds a "◀ App" breadcrumb to the status bar and can take the foreground mid-test.
simctl listapps "$SIM" | plutil -convert json -o - - | python3 -I -c '
import json, sys
for bundle, info in json.load(sys.stdin).items():
    if info.get("ApplicationType") == "User" and not bundle.startswith("com.meltemiapps.epistoli"):
        print(bundle)' | while read -r other; do simctl terminate "$SIM" "$other" 2>/dev/null || true; done

# Clean start: no app, no keychain items left from earlier runs.
simctl uninstall "$SIM" "$APP_ID" 2>/dev/null || true
simctl uninstall "$SIM" "$RUNNER_ID" 2>/dev/null || true
simctl keychain "$SIM" reset

xcodebuild test-without-building -project Epistoli.xcodeproj -scheme EpistoliScreenshots \
  -destination "id=$SIM" ${SET:+-DVTSimulatorSetLocation="$SET"} -derivedDataPath "$BUILD" -resultBundlePath "$WORK/result.xcresult" \
  -only-testing "EpistoliUITests/StoreScreenshots/testStoreScreens" >"$WORK/test.log" 2>&1 \
  || { tail -30 "$WORK/test.log"; exit 1; }

xcrun xcresulttool export attachments --path "$WORK/result.xcresult" --output-path "$WORK/attachments" >/dev/null
python3 -I - "$WORK/attachments" "$OUT" "$SIZE" <<'PY'
import json, pathlib, shutil, subprocess, sys
src, out, size = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
want_w, want_h = (int(x) for x in size.split("x"))
count = 0
for test in json.loads((src / "manifest.json").read_text()):
    for a in test["attachments"]:
        name = a["suggestedHumanReadableName"].split("_")[0]
        dest = out / f"{name}.png"
        shutil.copy(src / a["exportedFileName"], dest)
        info = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(dest)], capture_output=True, text=True).stdout
        w = int(info.split("pixelWidth: ")[1].split()[0]); h = int(info.split("pixelHeight: ")[1].split()[0])
        if (w, h) != (want_w, want_h):
            sys.exit(f"store_screenshots: {dest} is {w}x{h}, expected {size}")
        print(f"store_screenshots: {dest} {w}x{h}")
        count += 1
if count != 7:
    sys.exit(f"store_screenshots: expected 7 screenshots, got {count}")
PY
echo "store_screenshots: done"
