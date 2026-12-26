#!/usr/bin/env bash
# Compare the JSON depth and size scan with JSONDecoder on seeded documents.
#
#   Tools/fuzz-json-scan.sh [FIRST_SEED] [CASES] [SCANNER]
#   Tools/fuzz-json-scan.sh --check
#
# --check only compiles the fuzzer, so that CI notices when it stops building.
# SCANNER tests another revision of JSONScan.swift. It defaults to this checkout's.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
check=
if [[ ${1:-} == --check ]]; then
  check=1
  shift
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "${3:-$root/Shared/RecordIO/JSONScan.swift}" "$work/JSONScan.swift"
cp "$root/Shared/RecordIO/CheckedJSON.swift" "$root/Tools/JSONScanFuzz.swift" "$work/"
optimise=-O
if [[ $check ]]; then optimise=-Onone; fi
(cd "$work" && swiftc "$optimise" -warnings-as-errors -parse-as-library -package-name fuzz \
  JSONScan.swift CheckedJSON.swift JSONScanFuzz.swift -o fuzz)
if [[ $check ]]; then exit 0; fi
"$work/fuzz" "${1:-0}" "${2:-1000000}"
