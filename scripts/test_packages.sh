#!/usr/bin/env bash
# test_packages.sh [plain|thread|address] [package ...]
# Runs the package suites that don't depend on each other side by side (three at a time), each in
# its own build folder under build/spm/, and prints one line per package. Full logs: build/logs/.
set -uo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-plain}"; shift || true
PACKAGES=("$@"); [[ ${#PACKAGES[@]} -eq 0 ]] && PACKAGES=(EpistoliCore SealedCrypto SealedStorage KeyExchange Messaging)
mkdir -p build/logs build/tmp build/spm
export TMPDIR="$PWD/build/tmp/"
run() {
  local p="$1" mode="$2" log="build/logs/spm-$1-$2.log" flags=()
  [[ "$mode" != plain ]] && flags=(--sanitize "$mode")
  if swift test --package-path "Packages/$p" --scratch-path "build/spm/$p-$mode" ${flags[@]+"${flags[@]}"} >"$log" 2>&1 \
     && ! grep -qE "WARNING: ThreadSanitizer|ERROR: AddressSanitizer" "$log"; then
    echo "ok    $p ($mode): $(grep -aE 'Test run with' "$log" | tail -1 | sed 's/^[^T]*//')"
  else
    echo "FAIL  $p ($mode): $log"; grep -aE "^/.*error:|recorded an issue|Sanitizer:" "$log" | sort -u | sed "s#$PWD/##" | cut -c1-300 | head -25; return 1
  fi
}
export -f run
printf '%s\n' "${PACKAGES[@]}" | xargs -P 3 -I{} bash -c "run {} $MODE"
