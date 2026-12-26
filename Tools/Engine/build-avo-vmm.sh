#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
source "$root/Tools/Engine/avo-source.sh"

engine='avo-vmm'
licenses=licenses
if [[ ${1-} == --dev ]]; then
    engine='avo-vmm-dev'
    licenses='licenses-dev'
    shift
fi
crates=
if [[ ${1-} == --offline && $# == 3 ]]; then
    crates=$(cd "$3" && pwd)
    set -- "$2"
elif (( $# > 1 )) || [[ ${1-} == -* ]]; then
    echo "Usage: $0 [--dev] [avo.tar.gz]" >&2
    echo "       $0 [--dev] --offline avo.tar.gz crate-archives" >&2
    exit 2
fi
if [[ $(uname -sm) != "Darwin arm64" ]]; then
    echo "Build avo-vmm on an Apple silicon Mac using an arm64 shell." >&2
    exit 1
fi
tools=(cargo rustc python3 patch shasum tar lipo codesign plutil)
if (( $# == 0 )); then tools+=(curl); fi
for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done

work=$(cd "${TMPDIR:-/tmp}" && mktemp -d "$PWD/avo-vmm.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
avo="$root/ThirdParty/AvoEngine"
unpack_avo "$avo" "$work" "$work" "${1-}"
cd "$work"
mkdir -p licenses/avo
cp LICENSE NOTICE "$avo/LICENSE-BSD-3-Clause" "$avo/README.md" licenses/avo/
for patch in "$root"/Tools/Engine/patches/*.patch; do
    # The hardening patches come last. The developer engine leaves them out.
    if [[ $engine == avo-vmm-dev && ${patch##*/} == [0-9][0-9][0-9][0-9]-harden-* ]]; then break; fi
    patch -p1 < "$patch"
done

if [[ -n $crates ]]; then
    while read -r name _ _ _ crate_sha256; do
        cat < "$crates/$name.tar.gz" > "$name.tar.gz"
        printf '%s  %s\n' "$crate_sha256" "$name.tar.gz" | shasum -a 256 -c -
        mkdir -p "engine/hvf/crates/$name"
        tar -xzf "$name.tar.gz" --strip-components 1 -C "engine/hvf/crates/$name"
    done < "$root/Tools/Engine/avo-vmm-crates.txt"
    patch -p1 < "$root/Tools/Engine/avo-vmm-offline.patch"
    cp "$root/Tools/Engine/avo-vmm-crates.txt" licenses/avo/
    export CARGO_NET_OFFLINE=true
fi

cd engine/hvf
export MACOSX_DEPLOYMENT_TARGET=15.0
# Keep panic locations useful without embedding the user's home directory.
# Let rustc do the remap. Including the random path in RUSTFLAGS would also
# change Cargo's crate identifiers and the order of the generated code.
if [[ -z ${RUSTC_WRAPPER:-} ]]; then
    export RUSTC_WRAPPER="$work/rustc-remap"
    cat > "$RUSTC_WRAPPER" <<'WRAPPER'
#!/bin/sh
# rustc uses the last matching prefix. Keep the specific paths last.
exec "$@" "--remap-path-prefix=$HOME=home" \
    "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo" "--remap-path-prefix=$TMPDIR=avo"
WRAPPER
    chmod +x "$RUSTC_WRAPPER"
fi
cargo build --locked --release -p avo-vmm --target-dir "$work/target"
python3 "$root/Tools/Engine/collect-avo-licenses.py" "$work/licenses"
binary="$work/$engine"
mv "$work/target/release/avo-vmm" "$binary"
lipo "$binary" -verify_arch arm64
entitlements="$root/Tools/Engine/Engine.entitlements"
codesign --force --sign - --entitlements "$entitlements" "$binary"
codesign --verify --strict "$binary"
codesign --display --xml --entitlements - "$binary" | plutil -convert xml1 -o "$work/signed.plist" -
plutil -convert xml1 -o "$work/expected.plist" "$entitlements"
cmp "$work/expected.plist" "$work/signed.plist"

dest="$root/build/Engine"
if [[ -L "$dest" || -L "$dest/$engine" || ( -e "$dest/$engine" && ! -f "$dest/$engine" ) ]]; then
    echo "Refusing to replace an unrelated engine path at $dest" >&2
    exit 1
fi
mkdir -p "$dest"
# Replace only the generated notices. Other files in Engine belong to the user.
if [[ -e "$dest/$licenses" || -L "$dest/$licenses" ]]; then
    if [[ -L "$dest/$licenses" ]] || ! grep -qxF 'Emulatte avo-vmm licences' "$dest/$licenses/INDEX.txt"; then
        echo "Refusing to replace unrelated licences at $dest/$licenses" >&2
        exit 1
    fi
    mv "$dest/$licenses" "$work/previous-licenses"
fi
if ! mv "$work/licenses" "$dest/$licenses" || ! mv "$binary" "$dest/"; then
    if [[ ! -d "$work/licenses" ]]; then mv "$dest/$licenses" "$work/licenses"; fi
    if [[ -d "$work/previous-licenses" ]]; then mv "$work/previous-licenses" "$dest/$licenses"; fi
    exit 1
fi
echo "Built $dest/$engine with notices in $dest/$licenses"
