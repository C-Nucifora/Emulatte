#!/bin/bash
# Put the engine, renderer and licences inside a copy of the development app and
# sign every Mach-O from the inside out.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
here="$root/Tools/Release"
# shellcheck source=Tools/Release/common.sh
source "$here/common.sh"
# shellcheck source=/dev/null
source "$here/version"

usage() {
    cat >&2 <<EOF
Usage: $0 --avb-key FILE [options]
  --avb-key FILE           public key the Android images are signed with, the player-*.avbpubkey
                           file from Android/Image/release/release.py
  --identity NAME          "Developer ID Application: ..." (default: ad hoc, for testing)
  --min-image-sequence N   oldest image package the app takes, needed with --identity
  --min-rollback-index N   oldest rollback index the engine starts, needed with --identity
  --newest-release FILE    manifest.json of the newest image package, needed with --identity
  --manifest-url URL       HTTPS address of manifest.json, paired with --public-key
  --public-key FILE        trusted P-256 public PEM for image downloads, repeat for rotation
  --expected-manifest-url URL  address from the release record, needed with --identity
  --public-key-digest SHA256   recorded DER digest, repeat for each trusted key with --identity
  --app PATH               development app (default: build/Emulatte.app)
  --engine DIR             holds avo-vmm and licenses (default: build/Engine)
  --renderer DIR           holds lib64 and licenses (default: build/Renderer)
  --output PATH            release app to write (default: build/release/Emulatte.app)
  --sparkle FRAMEWORK      add Sparkle.framework
  --sparkle-license FILE   its licence (default: LICENSE beside the framework)
  --feed-url URL           SUFeedURL, needs --sparkle and --update-public-key
  --update-public-key KEY  SUPublicEDKey, needs --sparkle
EOF
    exit 2
}

identity=-
download=()
record=()
app="$root/build/Emulatte.app"
engine="$root/build/Engine"
renderer="$root/build/Renderer"
out="$root/build/release/Emulatte.app"
sparkle='' sparkle_license='' feed='' public_key='' avb_key='' min_sequence='' min_index='' newest=''
while (( $# )); do
    (( $# >= 2 )) || usage
    case $1 in
        --avb-key) avb_key=$2 ;;
        --identity) identity=$2 ;;
        --min-image-sequence) min_sequence=$2 ;;
        --min-rollback-index) min_index=$2 ;;
        --newest-release) newest=$2 ;;
        --manifest-url | --public-key) download+=("$1" "$2") ;;
        --expected-manifest-url | --public-key-digest) record+=("$1" "$2") ;;
        --app) app=$2 ;;
        --engine) engine=$2 ;;
        --renderer) renderer=$2 ;;
        --output) out=$2 ;;
        --sparkle) sparkle=$2 ;;
        --sparkle-license) sparkle_license=$2 ;;
        --feed-url) feed=$2 ;;
        --update-public-key) public_key=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[[ -n $identity ]] || die "--identity is empty. Name a Developer ID identity, or leave the option out."
# Without the key Sparkle can't check that an update came from us.
[[ -z $feed || -n $public_key ]] || die '--feed-url needs --update-public-key.'
# The release engine starts nothing without this key.
[[ -n $avb_key ]] || die '--avb-key is missing. Pass the player-*.avbpubkey file that Android/Image/release/release.py wrote beside the images.'
avb_digest=$(python3 -I "$here/avb-key.py" "$avb_key")
checks=(--avb-digest "$avb_digest")
# There is no default for a release. Only a person knows what may still start.
if [[ $identity != - || -n $min_sequence$min_index ]]; then
    [[ -n $min_sequence && -n $min_index ]] ||
        die 'Pass both --min-image-sequence and --min-rollback-index. See "The oldest Android a release takes" in Tools/Release/README.md.'
    problem=$(check_floors "$min_sequence" "$min_index") || die "$problem"
    checks+=(--min-image-sequence "$min_sequence" --min-rollback-index "$min_index")
fi
[[ $identity == - || -n $newest ]] ||
    die '--newest-release is missing. Pass the manifest.json of the newest image package, so that the app can take it.'
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $BUILD =~ ^[1-9][0-9]*$ ]] ||
    die "Bad VERSION or BUILD in $here/version."
if [[ -n $newest ]]; then
    checks+=(--newest-release "$newest" ${record[@]+"${record[@]}"})
    if [[ $identity != - ]]; then record+=(--require-record); fi
elif (( ${#download[@]} || ${#record[@]} )); then
    die "Pass --newest-release to check the download settings."
fi

[[ $(uname -sm) == 'Darwin arm64' ]] || die 'Run this on an Apple silicon Mac.'
[[ -f $app/Contents/Info.plist && -x $app/Contents/MacOS/Emulatte ]] ||
    die "No development app at $app. Run Tools/build-macos.sh."
[[ -f $engine/avo-vmm && -f $engine/licenses/INDEX.txt ]] ||
    die "No engine and licences in $engine. Run Tools/Engine/build-avo-vmm.sh."
answer=$(check_release_engine "$engine/avo-vmm") || die "$answer"
libraries=(lib64/libgfxstream_backend.dylib lib64/vulkan/libvulkan.dylib lib64/vulkan/libMoltenVK.dylib)
for file in "${libraries[@]}" lib64/vulkan/MoltenVK_icd.json source.properties licenses/INDEX.txt; do
    [[ -f $renderer/$file ]] || die "The renderer is missing $renderer/$file. Run Tools/Engine/build-renderer.sh."
done
if [[ -z $sparkle && -d $app/Contents/Frameworks/Sparkle.framework ]]; then
    sparkle="$app/Contents/Frameworks/Sparkle.framework"
    sparkle_license=${sparkle_license:-${SWIFT_BUILD_PATH:-$root/.build}/checkouts/Sparkle/LICENSE}
fi
if [[ -n $sparkle ]]; then
    [[ -x $sparkle/Versions/B/Autoupdate ]] || die "$sparkle is not a Sparkle 2 framework."
    sparkle_license=${sparkle_license:-$(dirname "$sparkle")/LICENSE}
    [[ -s $sparkle_license ]] || die "Missing Sparkle's licence at $sparkle_license. Pass --sparkle-license."
elif [[ -n $feed$public_key$sparkle_license ]]; then
    die '--feed-url, --update-public-key and --sparkle-license need --sparkle.'
fi
[[ -z $feed || $feed == https://* ]] || die 'The update feed must use https.'
check_replaceable_app "$out"

mkdir -p "$(dirname "$out")"
# Stage beside the destination so the last step is a rename on one volume.
work=$(mktemp -d "$(dirname "$out")/.package.XXXXXX")
trap 'rm -rf "$work"' EXIT
stage="$work/Emulatte.app"
contents="$stage/Contents"
ditto --norsrc --noextattr --noqtn "$app" "$stage"
rm -rf "$contents/_CodeSignature" "$contents/Frameworks/Sparkle.framework"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$contents/Info.plist"
if [[ -n $min_sequence ]]; then
    plutil -replace EmulatteMinimumImageSequence -integer "$min_sequence" "$contents/Info.plist"
    plutil -replace EmulatteMinimumRollbackIndex -integer "$min_index" "$contents/Info.plist"
fi

if [[ -n $newest ]]; then
    problem=$(check_newest_release "$newest" "$VERSION" "$avb_digest" "${min_sequence:-1}" "${min_index:-0}" \
        "$contents/Info.plist" ${download[@]+"${download[@]}"} ${record[@]+"${record[@]}"}) || die "$problem"
fi

# Remove first, so that a link in the development app can't send the copy elsewhere.
rm -f "$contents/Resources/Emulatte.avbpubkey"
cp "$avb_key" "$contents/Resources/Emulatte.avbpubkey"
chmod 644 "$contents/Resources/Emulatte.avbpubkey"

# Code goes in Helpers and Frameworks. Data and licences go in Resources.
mkdir -p "$contents/Helpers" "$contents/Frameworks" "$contents/Resources/Licenses"
cp "$engine/avo-vmm" "$contents/Helpers/avo-vmm"
chmod 755 "$contents/Helpers/avo-vmm"
for file in "${libraries[@]}"; do
    cp "$renderer/$file" "$contents/Frameworks/"
done
python3 -I "$here/extract-layer.py" "$engine/avo-vmm" "$contents/Frameworks/libVkLayer_avo_native_astc.dylib"

# The engine wants lib64/ and lib64/vulkan/ under one folder. That folder holds
# the data files and relative links to the libraries in Frameworks.
view="$contents/Resources/Renderer"
mkdir -p "$view/lib64/vulkan" "$view/avo-layer"
cp "$renderer/source.properties" "$view/"
cp "$renderer/lib64/vulkan/MoltenVK_icd.json" "$view/lib64/vulkan/"
ln -s ../../../Frameworks/libgfxstream_backend.dylib "$view/lib64/"
ln -s ../../../../Frameworks/libvulkan.dylib "$view/lib64/vulkan/"
ln -s ../../../../Frameworks/libMoltenVK.dylib "$view/lib64/vulkan/"
cp "$here/VkLayer_avo_native_astc.json" "$view/avo-layer/"
ln -s ../../../Frameworks/libVkLayer_avo_native_astc.dylib "$view/avo-layer/"

ditto --norsrc --noextattr --noqtn "$engine/licenses" "$contents/Resources/Licenses/Engine"
ditto --norsrc --noextattr --noqtn "$renderer/licenses" "$contents/Resources/Licenses/Renderer"

if [[ -n $sparkle ]]; then
    framework="$contents/Frameworks/Sparkle.framework"
    ditto --norsrc --noextattr --noqtn "$sparkle" "$framework"
    # The XPC services are only for sandboxed apps.
    rm -rf "$framework/XPCServices" "$framework/Versions/B/XPCServices"
    mkdir -p "$contents/Resources/Licenses/Sparkle"
    cp "$sparkle_license" "$contents/Resources/Licenses/Sparkle/LICENSE"
    commands=$(otool -l "$contents/MacOS/Emulatte")
    if ! grep -q ' path @executable_path/../Frameworks ' <<< "$commands"; then
        install_name_tool -add_rpath @executable_path/../Frameworks "$contents/MacOS/Emulatte"
    fi
    if [[ -n $feed ]]; then plutil -replace SUFeedURL -string "$feed" "$contents/Info.plist"; fi
    if [[ -n $public_key ]]; then
        plutil -replace SUPublicEDKey -string "$public_key" "$contents/Info.plist"
        plutil -replace SURequireSignedFeed -bool true "$contents/Info.plist"
        plutil -replace SUVerifyUpdateBeforeExtraction -bool true "$contents/Info.plist"
    fi
fi
plutil -lint "$contents/Info.plist" >/dev/null
python3 -I "$here/check-licenses.py" --renderer-sources "$root/Tools/Engine/renderer.sources" \
    --renderer-properties "$contents/Resources/Renderer/source.properties" \
    "$contents/Resources/Licenses"

# Debug symbol entries name the source and object folders on the build Mac.
strip -S "$contents/MacOS/Emulatte" "$contents/Helpers/avo-vmm"

# Drop search paths into Xcode or a build folder. Users don't have them.
while IFS= read -r file; do
    otool -l "$file" | awk '/cmd LC_RPATH/ { r = 1 } r && $1 == "path" { print $2; r = 0 }' | sort -u |
        while IFS= read -r path; do
            case $path in
                @executable_path* | @loader_path* | /usr/lib/swift) ;;
                *) install_name_tool -delete_rpath "$path" "$file" ;;
            esac
        done
done < <(machos "$contents")
# SwiftPM checks its files out read-only, and both xattr and codesign need to write.
chmod -R u+w "$stage"
xattr -cr "$stage"

flags=(--force --sign "$identity" --options runtime)
if [[ $identity == - ]]; then
    flags+=(--timestamp=none)
    # An ad hoc signature has no team, so library validation would refuse our own libraries.
    engine_entitlements="$here/adhoc-engine.entitlements"
    app_entitlements="$here/app.entitlements"
    if [[ -n $sparkle ]]; then app_entitlements="$here/adhoc-app.entitlements"; fi
else
    flags+=(--timestamp)
    engine_entitlements="$here/engine.entitlements"
    app_entitlements="$here/app.entitlements"
fi

for name in libMoltenVK libvulkan libgfxstream_backend libVkLayer_avo_native_astc; do
    codesign "${flags[@]}" --identifier "org.local.emulatte.$name" "$contents/Frameworks/$name.dylib"
done
codesign "${flags[@]}" --identifier org.local.emulatte.avo-vmm \
    --entitlements "$engine_entitlements" "$contents/Helpers/avo-vmm"
if [[ -n $sparkle ]]; then
    codesign "${flags[@]}" "$framework/Versions/B/Autoupdate"
    codesign "${flags[@]}" "$framework/Versions/B/Updater.app"
    codesign "${flags[@]}" "$framework"
fi
codesign "${flags[@]}" --entitlements "$app_entitlements" "$stage"

if [[ $identity != - && $(signing_kind "$stage") != developerid ]]; then
    die "The identity \"$identity\" is not a Developer ID Application certificate."
fi
"$here/verify.sh" "${checks[@]}" "$stage"

check_replaceable_app "$out"
if [[ -d $out ]]; then mv "$out" "$work/previous.app"; fi
if ! mv "$stage" "$out"; then
    if [[ -d $work/previous.app ]]; then mv "$work/previous.app" "$out"; fi
    exit 1
fi
echo "Packaged $out ($VERSION, build $BUILD)"
echo "Android public key SHA-256 $avb_digest"
if [[ -n $min_sequence ]]; then echo "Oldest Android: image sequence $min_sequence, rollback index $min_index"; fi
