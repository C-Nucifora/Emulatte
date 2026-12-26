#!/bin/bash
# setup.sh WORK [--fixes]
# Puts the pinned engine source with the patch series into WORK/engine, and a
# crate that builds its instance.rs on this machine into WORK/port. With
# --fixes it also applies fixes/*.diff, in name order.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=${1:?usage: setup.sh WORK [--fixes]}
source "$root/Tools/Engine/avo-source.sh"

mkdir -p "$work/downloads"
work=$(cd "$work" && pwd)
archive="$work/downloads/avo-$avo_revision.tar.gz"
[[ -s $archive ]] || curl -fsSL "https://codeload.github.com/nizwar/avo/tar.gz/$avo_revision" -o "$archive"
sum=$(if command -v sha256sum >/dev/null; then sha256sum "$archive"; else shasum -a 256 "$archive"; fi | cut -d' ' -f1)
[[ $sum == "$avo_sha256" ]] || { echo "$archive is not the pinned file" >&2; exit 1; }

rm -rf "$work/engine" "$work/port"
mkdir -p "$work/engine"
top="avo-$avo_revision"
tar -xzf "$archive" -C "$work/engine" --strip-components 1 \
    "$top/engine/hvf" "$top/guest/gfxsync/src/frag_outputs.c" "$top/guest/gfxsync/src/frag_outputs.h"
for patch in "$root"/Tools/Engine/patches/*.patch; do
    patch -d "$work/engine" -p1 -s < "$patch"
done
if [[ ${2-} == --fixes ]]; then
    for fix in "$here"/fixes/*.diff; do
        echo "applying ${fix##*/}"
        patch -d "$work/engine" -p1 -s < "$fix"
    done
fi

source="$work/engine/engine/hvf/vmm/src"
mkdir -p "$work/port/src/instance/tests"
cp "$here/port/Cargo.toml" "$work/port/"
cp "$here/port/src/lib.rs" "$here/port/src/shim.rs" "$source/android.rs" "$source/sparse.rs" "$work/port/src/"
# The only changes to the module under test: where libc comes from, and one
# more test module, beside the helpers of the update tests.
{ cat "$source/instance.rs"; echo 'use crate::shim as libc;'; } > "$work/port/src/instance.rs"
mkdir -p "$work/port/src/instance/tests/updates"
cp "$source/instance/tests.rs" "$work/port/src/instance/tests.rs"
{ cat "$source/instance/tests/updates.rs"; echo 'mod review;'; } > "$work/port/src/instance/tests/updates.rs"
cp "$here/tests/review.rs" "$work/port/src/instance/tests/updates/review.rs"
echo "ready in $work"
