#!/usr/bin/env bash
# checkpoint_f.sh: key backup and restore, block and report, on two simulators, with screenshots.
#
# Maria (A) and Nikos (B) onboard and add each other (ChatDemo steps). Maria backs up with the
# suggested words, then her simulator is reset (app deleted, keychain reset, app reinstalled): a
# "new phone". Onboarding finds the backup in the shared loopback folder, refuses a wrong
# passphrase and restores with the right one. The script checks the fingerprint is unchanged, and
# Nikos and Maria chat with no key-change banner. Then Nikos blocks Maria and opens Report; Maria's
# next message never reaches him.
#
# Usage: scripts/checkpoint_f.sh <output-dir>
# Always the loopback transport, unsigned, whatever Config/Local.xcconfig says (it may turn on CloudKit).
# Same simulator handling as checkpoint_c.sh: "Checkpoint A" and "Checkpoint B" are booted once and
# never erased; each attempt uninstalls, resets the simulator keychain and reinstalls, and writes to
# its own folder, <output-dir>/attempts/<timestamp>/. Earlier attempts are never deleted.
# A step is retried once only for the two simulator start-up errors below; anything else stops the run.
set -euo pipefail

OUT="${1:?usage: scripts/checkpoint_f.sh <output-dir>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
APP_ID="com.meltemiapps.epistoli"
RUNNER_ID="com.meltemiapps.epistoli.uitests.xctrunner"
WARMUP_SECONDS=20
# The only failures that get one retry: simulator start-up errors, before the test touches the app.
STARTUP_ERRORS='Timed out while acquiring background assertion|Failed to establish communication with the test runner'

RUNTIME="$(xcrun simctl list runtimes -j | python3 -I -c '
import json, sys
rs = [r for r in json.load(sys.stdin)["runtimes"] if r["platform"] == "iOS" and r["isAvailable"]]
print(sorted(rs, key=lambda r: [int(x) for x in r["version"].split(".")])[-1]["identifier"])')"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
BUILD="$OUT/build"
ATTEMPT="$OUT/attempts/$(date +%Y%m%d-%H%M%S)"
RESULTS="$ATTEMPT/results"
SHOTS="$ATTEMPT/screenshots"
LOGS="$ATTEMPT/logs"
LOOP="$ATTEMPT/loopback"
mkdir -p "$RESULTS" "$SHOTS" "$LOGS" "$LOOP"
echo "checkpoint_f: attempt folder $ATTEMPT"

sim() {  # sim <name>: UDID of the named simulator, creating it if needed
  local udid
  udid="$(xcrun simctl list devices -j | python3 -I -c '
import json, sys
name = sys.argv[1]
for devs in json.load(sys.stdin)["devices"].values():
    for d in devs:
        if d["name"] == name and d["isAvailable"]:
            print(d["udid"]); sys.exit()' "$1")"
  [[ -n "$udid" ]] || udid="$(xcrun simctl create "$1" "$DEVICE_TYPE" "$RUNTIME")"
  echo "$udid"
}

A="$(sim "Checkpoint A")"
B="$(sim "Checkpoint B")"
for d in "$A" "$B"; do
  xcrun simctl bootstatus "$d" -b >/dev/null   # boots it if needed, waits until ready
done
echo "checkpoint_f: A=$A B=$B runtime=$RUNTIME"

# Export whatever screenshots exist, even when a step fails, named <run>--<shot>.png.
export_shots() {
  local bundle label tmp
  for bundle in "$RESULTS"/*.xcresult; do
    [[ -e "$bundle" ]] || continue
    label="$(basename "$bundle" .xcresult)"
    tmp="$ATTEMPT/tmp-$label"
    rm -rf "$tmp"
    xcrun xcresulttool export attachments --path "$bundle" --output-path "$tmp" >/dev/null 2>&1 || continue
    python3 -I - "$tmp" "$SHOTS" "$label" <<'PY'
import json, pathlib, shutil, sys
tmp, shots, label = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
manifest = tmp / "manifest.json"
if manifest.exists():
    for test in json.loads(manifest.read_text()):
        for a in test["attachments"]:
            name = a["suggestedHumanReadableName"].split("_")[0]
            shutil.copy(tmp / a["exportedFileName"], shots / f"{label}--{name}.png")
PY
    rm -rf "$tmp"
  done
  echo "checkpoint_f: screenshots in $SHOTS"
  ls "$SHOTS"
}
trap export_shots EXIT

cd "$ROOT"
xcodegen generate --quiet   # picks up new test files
xcodebuild build-for-testing -project Epistoli.xcodeproj -scheme EpistoliScreenshots \
  -destination "id=$A" -derivedDataPath "$BUILD" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS= TRANSPORT_KIND=loopback -quiet
APP="$BUILD/Build/Products/Debug-iphonesimulator/Epistoli.app"

# Clean state: uninstall, reset keychain, reinstall, then launch once and wait so the first UI test
# doesn't meet a cold simulator.
for d in "$A" "$B"; do
  xcrun simctl terminate "$d" "$APP_ID" 2>/dev/null || true
  xcrun simctl uninstall "$d" "$APP_ID" 2>/dev/null || true
  xcrun simctl uninstall "$d" "$RUNNER_ID" 2>/dev/null || true
  xcrun simctl keychain "$d" reset
  xcrun simctl install "$d" "$APP"
  xcrun simctl launch "$d" "$APP_ID" >/dev/null
done
echo "checkpoint_f: warm-up ${WARMUP_SECONDS}s"
sleep "$WARMUP_SECONDS"
for d in "$A" "$B"; do xcrun simctl terminate "$d" "$APP_ID" 2>/dev/null || true; done

attempt_test() {  # attempt_test <udid> <bundle-label> <test> [VAR=value ...]
  local udid="$1" label="$2" test="$3"; shift 3
  local vars=()
  for kv in "$@"; do vars+=("TEST_RUNNER_$kv"); done
  env ${vars[@]+"${vars[@]}"} xcodebuild test-without-building -project Epistoli.xcodeproj -scheme EpistoliScreenshots \
    -destination "id=$udid" -derivedDataPath "$BUILD" -resultBundlePath "$RESULTS/$label.xcresult" \
    -only-testing "EpistoliUITests/$test" -quiet >"$LOGS/$label.log" 2>&1 || return 1
  # -only-testing a test that isn't in the build runs nothing and still succeeds.
  local ran
  ran="$(xcrun xcresulttool get test-results summary --path "$RESULTS/$label.xcresult" \
    | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("passedTests", 0))')"
  [[ "$ran" -ge 1 ]] || { echo "checkpoint_f: $label ran no tests" | tee -a "$LOGS/$label.log"; return 1; }
}

startup_error() {  # startup_error <bundle-label>: true if the run failed with a simulator start-up error
  local label="$1"
  { cat "$LOGS/$label.log"
    xcrun xcresulttool get test-results summary --path "$RESULTS/$label.xcresult" 2>/dev/null || true
  } | grep -Eq "$STARTUP_ERRORS"
}

run() {  # run <udid> <label> <test> [VAR=value ...]
  local udid="$1" label="$2" test="$3"; shift 3
  echo "checkpoint_f: $label ($test)"
  if attempt_test "$udid" "$label" "$test" "$@"; then return 0; fi
  if startup_error "$label"; then
    echo "checkpoint_f: $label hit a simulator start-up error; retrying once"
    if attempt_test "$udid" "$label-retry" "$test" "$@"; then return 0; fi
    label="$label-retry"
  fi
  echo "checkpoint_f: $label FAILED; log: $LOGS/$label.log"
  tail -20 "$LOGS/$label.log"
  return 1
}

A_ENV=("LOOPBACK_ROOT=$LOOP" "BG=aegean")
B_ENV=("LOOPBACK_ROOT=$LOOP" "BG=sunset")

run "$A" a01-onboard ChatDemo/test1_Onboard "${A_ENV[@]}" "USER_NAME=Maria"
CODE_A="$(xcrun simctl pbpaste "$A")"
run "$B" b01-onboard ChatDemo/test1_Onboard "${B_ENV[@]}" "USER_NAME=Nikos"
CODE_B="$(xcrun simctl pbpaste "$B")"
run "$B" b02-add-maria ChatDemo/test2_AddContact "${B_ENV[@]}" "PEER_CODE=$CODE_A" "TAG=b02"
run "$A" a02-add-nikos ChatDemo/test2_AddContact "${A_ENV[@]}" "PEER_CODE=$CODE_B" "TAG=a02"

run "$A" f1-backup BackupDemo/testF1_BackUp "${A_ENV[@]}" "TAG=f1"
OUT_F1="$(xcrun simctl pbpaste "$A")"
PASSPHRASE="$(printf '%s\n' "$OUT_F1" | sed -n 1p)"
PRINT_BEFORE="$(printf '%s\n' "$OUT_F1" | sed -n 2p)"
[[ "$(wc -w <<<"$PASSPHRASE")" -eq 6 ]] || { echo "checkpoint_f: no passphrase from f1"; exit 1; }
ls "$LOOP/backup/KeyBackup.pgp" >/dev/null
# What the cloud would hold: no name, no passphrase, no fingerprint.
for needle in Maria Nikos "$PASSPHRASE"; do
  if LC_ALL=C grep -qF "$needle" "$LOOP/backup/KeyBackup.pgp"; then echo "checkpoint_f: '$needle' in the sealed backup"; exit 1; fi
done

# Maria's "new phone": the same simulator, wiped.
xcrun simctl terminate "$A" "$APP_ID" 2>/dev/null || true
xcrun simctl uninstall "$A" "$APP_ID"
xcrun simctl keychain "$A" reset
xcrun simctl install "$A" "$APP"
run "$A" f2-restore BackupDemo/testF2_Restore "${A_ENV[@]}" "PASSPHRASE=$PASSPHRASE" "TAG=f2"
run "$A" f3-same-key BackupDemo/testF3_SameKey "${A_ENV[@]}" "TAG=f3"
PRINT_AFTER="$(xcrun simctl pbpaste "$A")"
echo "checkpoint_f: fingerprint before: $PRINT_BEFORE"
echo "checkpoint_f: fingerprint after:  $PRINT_AFTER"
[[ -n "$PRINT_BEFORE" && "$PRINT_BEFORE" == "$PRINT_AFTER" ]] || { echo "checkpoint_f: fingerprint changed"; exit 1; }

run "$B" f4-nikos-writes BackupDemo/testF4_NoKeyChange "${B_ENV[@]}" "PEER=Maria" "TEXT=Is this still you?" "TAG=f4b"
run "$A" f4-maria-replies BackupDemo/testF4_NoKeyChange "${A_ENV[@]}" "PEER=Nikos" "EXPECT=Is this still you?" "TEXT=Yes, restored from my backup." "TAG=f4a"
run "$B" f5-block-report BackupDemo/testF5_BlockAndReport "${B_ENV[@]}" "PEER=Maria" "TAG=f5"
run "$A" f6-maria-writes BackupDemo/testF4_NoKeyChange "${A_ENV[@]}" "PEER=Nikos" "TEXT=Can you see this?" "TAG=f6a"
run "$B" f6-blocked-quiet BackupDemo/testF6_BlockedStaysQuiet "${B_ENV[@]}" "PEER=Maria" "EXPECT=Can you see this?" "TAG=f6b"
echo "checkpoint_f: all steps passed"
