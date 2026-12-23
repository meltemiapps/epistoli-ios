#!/usr/bin/env bash
# uitest_seed.sh <simulator-udid> <work-dir> [device set folder]
# Seeds a booted simulator with what the attach UI tests (UITests/AttachFlows.swift, SoakTest.swift)
# pick: a HEIC photo as the newest item in Photos, and epistoli-uitest.txt in Files › On My iPhone.
set -euo pipefail
SIM="$1"; SEED="$2"; SET="${3:-}"; mkdir -p "$SEED"
simctl() { if [[ -n "$SET" ]]; then xcrun simctl --set "$SET" "$@"; else xcrun simctl "$@"; fi; }
# A real HEIC (the format iPhones save), 1600 px, made from a macOS desktop picture.
SRC="/System/Library/Desktop Pictures/Mac Purple.heic"
[[ -f "$SRC" ]] || SRC="/System/Library/CoreServices/DefaultDesktop.heic"
sips -s format heic -Z 1600 "$SRC" --out "$SEED/photo.heic" >/dev/null
simctl addmedia "$SIM" "$SEED/photo.heic"
echo "seeded Photos: photo.heic"
printf 'Epistoli UI test file\n' > "$SEED/epistoli-uitest.txt"
GROUPS_OUT="$(simctl get_app_container "$SIM" com.apple.DocumentsApp groups 2>/dev/null || true)"
LOCAL="$(echo "$GROUPS_OUT" | awk '/FileProvider.LocalStorage/ {print $2}')"
if [[ -z "$LOCAL" ]]; then echo "Files local storage not found on $SIM" >&2; exit 1; fi
mkdir -p "$LOCAL/File Provider Storage"
cp "$SEED/epistoli-uitest.txt" "$LOCAL/File Provider Storage/"
echo "seeded Files: On My iPhone/epistoli-uitest.txt"
