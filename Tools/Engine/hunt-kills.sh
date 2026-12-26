#!/bin/bash
# hunt-kills.sh MODE SECONDS HITS BUDGET_GB [avo.tar.gz]
# Kills a process that writes to a disk image, over and over, and explains
# every byte it finds that should not be there. Only the loop branch has this.
#
# MODE is `plain`, which kills the strict test's own process, or `places`, whose
# process also asks where its blocks are on the device.
# BUDGET_GB is what the whole Mac may write from the start of this script to its
# end, with the checkout and the build. There is no default. hunt-guard.py ends
# everything at the budget. The hunt asks before each round of 25 kills. A round
# gives macOS at most 250 MB to write, usually about 25 MB, and the hunt stops
# by itself when less than 500 MB are left. See the engine guide.
# Set OUT to a new folder for the log and the disks with something wrong.
set -euo pipefail

usage="Usage: $0 mode seconds hits budget-gb [avo.tar.gz]"
mode=${1:?$usage} seconds=${2:?$usage} hits=${3:?$usage} budget=${4:?$usage}
root=$(cd "$(dirname "$0")/../.." && pwd -P)
if [[ -z ${AVO_GUARD:-} ]]; then
    exec "$root/Tools/Engine/hunt-guard.py" "$budget" "$0" "$@"
fi

# Nothing here may outlive the guard.
(while kill -0 "$AVO_GUARD_PID" 2>/dev/null; do sleep 1; done; kill -TERM -- "-$$") &
watch=$!
work=
trap 'kill "$watch" 2>/dev/null || true; [[ -z $work ]] || rm -rf "$work"' EXIT
trap 'exit 143' TERM INT HUP

OUT=${OUT:-$PWD/hunt-$(date +%H%M%S)}
mkdir "$OUT"
OUT=$(cd "$OUT" && pwd -P)
work=$(mktemp -d /tmp/avo.XXXXXXXX)

{
    git -C "$root" rev-parse HEAD
    sw_vers
    uname -v
    sysctl hw.model machdep.cpu.brand_string hw.ncpu hw.memsize hw.pagesize
    diskutil info "$(df "$work" | awk 'NR == 2 { print $1 }')" |
        grep -E 'File System Personality|Solid State|Protocol|Device Location|FileVault|Encrypted|Volume Free|Container Free|Virtual'
} 2>&1 | tee "$OUT/machine.txt" || true

"$root/Tools/Engine/engine-source.sh" checkout "$work/engine" "${@:5}"
cd "$work/engine/engine/hvf"
program=$(cargo test -p avo-vmm --bin avo-vmm --locked --no-run --message-format=json |
    python3 -c 'import json,sys; print([m["executable"] for m in map(json.loads, sys.stdin) if m.get("executable") and m["target"]["name"] == "avo-vmm"][-1])')
TMPDIR=$work AVO_HUNT=$mode AVO_HUNT_SECONDS=$seconds AVO_HUNT_HITS=$hits AVO_HUNT_KEEP=$OUT RUST_BACKTRACE=1 \
    "$program" --exact virtio::block::tests::punch::hunt::hunt --ignored --nocapture 2>&1 | tee "$OUT/hunt.txt"
grep -E '^===== (plain|places):' "$OUT/hunt.txt"
