#!/bin/bash
# setup.sh WORK [--fixes]
# Puts everything the rig needs into WORK, outside the repository: the pinned
# engine source with the patch series, a crate that builds avb.rs on this
# machine, avbtool from AOSP and engine.py from the release image branch.
# With --fixes it also applies fixes/*.diff, in name order.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=${1:?usage: setup.sh WORK [--fixes]}
fixes=${2-}
source "$root/Tools/Engine/avo-source.sh"

# external/avb at android-17.0.0_r2.
avb_commit=d0168f0691745c7e74c1c2ac6d644feb2f23a63c
avbtool_sha256=5698656733ef5077d62ee30395b5ad34295a0f170fb1ba570026c760ead83782
release_branch=${AVB_REVIEW_RELEASE_REF:-origin/work/release-image-2}

sum() {
    if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}
check() {
    [[ $(sum "$2") == "$1" ]] || { echo "$2 is not the pinned file" >&2; exit 1; }
}

mkdir -p "$work/downloads" "$work/tools"
work=$(cd "$work" && pwd)

archive="$work/downloads/avo-$avo_revision.tar.gz"
[[ -s $archive ]] || curl -fsSL "https://codeload.github.com/nizwar/avo/tar.gz/$avo_revision" -o "$archive"
check "$avo_sha256" "$archive"

rm -rf "$work/engine" "$work/port"
mkdir -p "$work/engine"
top="avo-$avo_revision"
tar -xzf "$archive" -C "$work/engine" --strip-components 1 \
    "$top/engine/hvf" "$top/guest/gfxsync/src/frag_outputs.c" "$top/guest/gfxsync/src/frag_outputs.h"
for patch in "$root"/Tools/Engine/patches/*.patch; do
    patch -d "$work/engine" -p1 -s < "$patch"
done
if [[ $fixes == --fixes ]]; then
    for fix in "$here"/fixes/*.diff; do
        echo "applying ${fix##*/}"
        patch -d "$work/engine" -p1 -s < "$fix"
    done
fi

source="$work/engine/engine/hvf/vmm/src"
mkdir -p "$work/port/src/avb"
cp "$here/port/Cargo.toml" "$here/port/build.rs" "$work/port/"
cp "$here/port/src/lib.rs" "$here/port/src/apple.rs" "$here/port/src/main.rs" "$work/port/src/"
cp -R "$here/port/fuzz" "$work/port/" 2>/dev/null || true
cp "$source/android.rs" "$source/sparse.rs" "$work/port/src/"
cp "$source/avb/tests.rs" "$source/avb/avbtool.hex" "$work/port/src/avb/"
cp "$here/port/src/review.rs" "$work/port/src/avb/review.rs"
# The only changes to the module under test.
grep -v '^    #\[link(name = "\(CoreFoundation\|Security\)", kind = "framework")\]$' "$source/avb.rs" > "$work/port/src/avb.rs"
[[ $(( $(wc -l < "$source/avb.rs") - $(wc -l < "$work/port/src/avb.rs") )) == 2 ]] || { echo "avb.rs no longer has the two framework lines" >&2; exit 1; }
printf '\npub mod review;\n' >> "$work/port/src/avb.rs"

avbtool="$work/tools/avbtool.py"
if [[ ! -s $avbtool ]]; then
    curl -fsSL "https://android.googlesource.com/platform/external/avb/+/$avb_commit/avbtool.py?format=TEXT" | base64 -d > "$avbtool"
fi
check "$avbtool_sha256" "$avbtool"

# The second oracle. Without the branch the rig runs with avbtool alone.
if git -C "$root" cat-file -e "$release_branch:Android/Image/release/engine.py" 2>/dev/null; then
    git -C "$root" show "$release_branch:Android/Image/release/engine.py" > "$work/tools/engine.py"
else
    echo "no $release_branch: the rig will skip engine.py" >&2
    rm -f "$work/tools/engine.py"
fi
echo "ready in $work"
