#!/usr/bin/env bash
# Compare Shared/PlayerCore/JSONScan.swift with JSONDecoder on seeded documents.
#
#   Tools/fuzz-json-scan.sh [FIRST_SEED] [CASES] [SCANNER]
#
# SCANNER defaults to the file in this checkout. To test another revision, pass
# <(git show REVISION:Shared/PlayerCore/JSONScan.swift) saved to a .swift file.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
scanner=${3:-$root/Shared/PlayerCore/JSONScan.swift}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$scanner" "$work/JSONScan.swift"
cp "$root/Tools/JSONScanFuzz.swift" "$work/JSONScanFuzz.swift"
(cd "$work" && swiftc -O -parse-as-library JSONScan.swift JSONScanFuzz.swift -o fuzz)
"$work/fuzz" "${1:-0}" "${2:-1000000}"
