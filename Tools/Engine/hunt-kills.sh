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
# Set KEEP to a folder for the program. It has the commit in its name, and the
# next run of the same commit uses it and builds nothing. MODE `build` only
# builds it, for example on another day.
#
# Only for a hosted Mac that is thrown away afterwards. It can't put a maximum on
# what reaches the SSD: the counter is read after the fact, and the build, macOS's
# own bookkeeping and writes on their way have no bound.
set -euo pipefail

if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted ]]; then
    echo "This runs only on a hosted Mac. It can't limit what it writes to the SSD." >&2
    exit 2
fi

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

commit=$(git -C "$root" rev-parse HEAD)
program=
if [[ -n ${KEEP:-} ]]; then
    if [[ -n $(git -C "$root" status --porcelain -- Tools ThirdParty) ]]; then
        echo "KEEP needs a checkout without changes" >&2
        exit 2
    fi
    mkdir -p "$KEEP"
    program=$(cd "$KEEP" && pwd -P)/hunt-$commit
fi
if [[ -z $program || ! -x $program ]]; then
    "$root/Tools/Engine/engine-source.sh" checkout "$work/engine" "${@:5}"
    # Without debug data and the cache for the next build, which nobody uses.
    built=$(cd "$work/engine/engine/hvf" &&
        CARGO_TARGET_DIR=$work/target CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 \
            cargo test -p avo-vmm --bin avo-vmm --locked --no-run --message-format=json |
        python3 -c 'import json,sys; print([m["executable"] for m in map(json.loads, sys.stdin) if m.get("executable") and m["target"]["name"] == "avo-vmm"][-1])')
    du -sk "$work" | awk '{ printf "the checkout and the build take %d MB\n", $1 / 1000 }' | tee -a "$OUT/machine.txt"
    if [[ -n $program ]]; then
        # Only whole under its name.
        cp "$built" "$program.part"
        mv "$program.part" "$program"
        # Nothing is read from the build any more, so the hunt has its room.
        rm -rf "$work/engine" "$work/target"
    else
        program=$built
    fi
else
    echo "using $program" | tee -a "$OUT/machine.txt"
fi
[[ $mode != build ]] || exit 0
cd "$work"
TMPDIR=$work AVO_HUNT=$mode AVO_HUNT_SECONDS=$seconds AVO_HUNT_HITS=$hits AVO_HUNT_KEEP=$OUT RUST_BACKTRACE=1 \
    "$program" --exact virtio::block::tests::punch::hunt::hunt --ignored --nocapture 2>&1 | tee "$OUT/hunt.txt"
grep -E '^===== (plain|places):' "$OUT/hunt.txt"
