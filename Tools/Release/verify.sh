#!/bin/bash
# Check a packaged app: signatures, entitlements, linked libraries, layout,
# licences and Gatekeeper's verdict. Changes nothing. It runs the packaged engine
# with --version, if its signature is intact. Exit 1 if any check fails.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
here="$root/Tools/Release"
# shellcheck source=Tools/Release/common.sh
source "$here/common.sh"

usage="Usage: $0 [--notarized] [--avb-digest SHA256] [--min-image-sequence N --min-rollback-index N] [--newest-release MANIFEST] [--expected-manifest-url URL --public-key-digest SHA256 ...] Emulatte.app"
notarized='' avb_digest='' want_sequence='' want_index='' newest=''
record=()
while [[ ${1-} == -* ]]; do
    case $1 in
        --notarized) notarized=yes; shift ;;
        --avb-digest)
            [[ ${2-} =~ ^[0-9a-f]{64}$ ]] || die '--avb-digest needs the SHA-256 of the Android public key, as 64 lower-case hex digits.'
            avb_digest=$2
            shift 2
            ;;
        --min-image-sequence) want_sequence=${2-}; shift; shift || die "$usage" ;;
        --min-rollback-index) want_index=${2-}; shift; shift || die "$usage" ;;
        --expected-manifest-url | --public-key-digest)
            [[ -n ${2-} ]] || die "$usage"
            record+=("$1" "$2")
            shift 2
            ;;
        --newest-release) newest=${2-}; shift; shift || die "$usage"; [[ -n $newest ]] || die "$usage" ;;
        *) die "$usage" ;;
    esac
done
(( $# == 1 )) || die "$usage"
if [[ -n $want_sequence$want_index ]]; then
    problem=$(check_floors "$want_sequence" "$want_index") || die "$problem"
fi
[[ -d $1/Contents ]] || die "No app bundle at $1"
app=$(cd "$1" && pwd -P)
contents="$app/Contents"
failures=0
fail() {
    echo "FAIL  $*"
    failures=$((failures + 1))
}
ok() { echo "ok    $*"; }
warn() { echo "WARN  $*"; }

kind=$(signing_kind "$app")
case $kind in
    adhoc | developerid) ok "signing: $kind" ;;
    *) fail "signing: $kind, expected ad hoc or Developer ID" ;;
esac
if [[ -n $notarized && $kind != developerid ]]; then fail '--notarized needs a Developer ID signature'; fi

if out=$(codesign --verify --deep --strict --verbose=2 "$app" 2>&1); then
    ok 'codesign --verify --deep --strict'
else
    fail "codesign --verify --deep --strict: $out"
fi

sparkle=
if [[ -d $contents/Frameworks/Sparkle.framework ]]; then sparkle=yes; fi

# The entitlements a file must have. Anything more or less fails.
expected_entitlements() {
    case $1 in
        Contents/Helpers/avo-vmm)
            if [[ $kind == adhoc ]]; then echo 'com.apple.security.cs.disable-library-validation '; fi
            echo 'com.apple.security.device.audio-input '
            echo 'com.apple.security.hypervisor '
            ;;
        Contents/MacOS/Emulatte)
            if [[ $kind == adhoc && -n $sparkle ]]; then echo 'com.apple.security.cs.disable-library-validation '; fi
            echo 'com.apple.security.device.audio-input '
            echo 'com.apple.security.device.camera '
            echo 'com.apple.security.personal-information.location '
            ;;
    esac
}

known() {
    case $1 in
        Contents/MacOS/Emulatte | Contents/Helpers/avo-vmm) return 0 ;;
        Contents/Frameworks/libgfxstream_backend.dylib | Contents/Frameworks/libvulkan.dylib) return 0 ;;
        Contents/Frameworks/libMoltenVK.dylib | Contents/Frameworks/libVkLayer_avo_native_astc.dylib) return 0 ;;
        Contents/Frameworks/Sparkle.framework/*) return 0 ;;
        *) return 1 ;;
    esac
}

# True if a path stays inside the bundle once links and .. are resolved. It need not exist.
within() {
    [[ $(python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1")/ == "$app/"* ]]
}

# Replaces the loader's variables in a path. $1 is the file that holds it.
expand() {
    local exe="$contents/MacOS"
    if [[ $1 == "$contents/Helpers/"* ]]; then exe="$contents/Helpers"; fi
    case $2 in
        @executable_path*) echo "$exe${2#@executable_path}" ;;
        @loader_path*) echo "$(dirname "$1")${2#@loader_path}" ;;
        *) echo "$2" ;;
    esac
}

# True if a loader path names a file inside the bundle. $1 is the file that
# refers to it, $2 the reference.
inside() {
    local from=$1 ref=$2 path rpath
    case $ref in
        @executable_path* | @loader_path*) path=$(expand "$from" "$ref") ;;
        @rpath/*)
            while IFS= read -r rpath; do
                [[ $rpath == @executable_path* || $rpath == @loader_path* ]] || continue
                if inside "$from" "$rpath/${ref#@rpath/}"; then return 0; fi
            done < <(rpaths "$from"; rpaths "$contents/MacOS/Emulatte")
            return 1
            ;;
        *) return 1 ;;
    esac
    [[ -e $path ]] && within "$path"
}
rpaths() {
    otool -l "$1" | awk '/cmd LC_RPATH/ { r = 1 } r && $1 == "path" { print $2; r = 0 }' | sort -u
}

team=
minimum=$(plist_value "$contents/Info.plist" LSMinimumSystemVersion) || fail 'Info.plist has no LSMinimumSystemVersion'
echo
echo 'Signature and entitlements of each Mach-O'
count=0
while IFS= read -r file; do
    relative=${file#"$app/"}
    count=$((count + 1))
    before=$failures
    known "$relative" || fail "$relative: unexpected Mach-O file"
    codesign --verify --strict "$file" 2>/dev/null || fail "$relative: signature does not verify"
    info=$(codesign -dvv "$file" 2>&1) || info=
    identifier=$(sed -n 's/^Identifier=//p' <<< "$info")
    grep -Eq '^CodeDirectory .*\(.*runtime.*\)' <<< "$info" || fail "$relative: no hardened runtime"
    found=$(codesign -d --entitlements - --xml "$file" 2>/dev/null | python3 -I -c '
import plistlib, sys
data = sys.stdin.buffer.read()
for key, value in sorted(plistlib.loads(data).items() if data else []):
    print(key if value is True else "%s=%r" % (key, value), end=" ")
') || found=unreadable
    wanted=$(expected_entitlements "$relative" | tr -d '\n')
    [[ $found == "$wanted" ]] || fail "$relative: entitlements [$found] expected [$wanted]"
    if [[ $kind == developerid ]]; then
        grep -q '^Timestamp=' <<< "$info" || fail "$relative: no secure timestamp"
        grep -q '^Authority=Developer ID Application:' <<< "$info" || fail "$relative: not signed with Developer ID"
        this_team=$(sed -n 's/^TeamIdentifier=//p' <<< "$info")
        team=${team:-$this_team}
        [[ -n $this_team && $this_team == "$team" ]] || fail "$relative: team $this_team differs from $team"
    fi

    lipo "$file" -verify_arch arm64 2>/dev/null || fail "$relative: no arm64 code"
    minos=$(otool -arch arm64 -l "$file" | awk '/LC_BUILD_VERSION/ { b = 1 } b && $1 == "minos" && !seen++ { print $2 }') || minos=
    if [[ -z $minos ]]; then
        fail "$relative: does not say which macOS it needs"
    elif [[ -n $minimum && $(printf '%s\n%s\n' "$minos" "$minimum" | sort -V | tail -n 1) != "$minimum" ]]; then
        fail "$relative: needs macOS $minos, the app says $minimum"
    fi
    own=$(otool -D "$file" | tail -n +2) || own=
    while IFS= read -r library; do
        [[ -n $library ]] || continue
        if grep -qxF -- "$library" <<< "$own"; then continue; fi
        case $library in
            /*/../*) fail "$relative: links $library, which hides where it leads" ;;
            /usr/lib/* | /System/Library/*) ;;
            *) inside "$file" "$library" || fail "$relative: links $library, outside the bundle and the system" ;;
        esac
    done < <(otool -L "$file" | awk '/^\t/ { sub(/^\t/, ""); sub(/ \(compatibility.*/, ""); print }' | sort -u)
    while IFS= read -r path; do
        case $path in
            '' | /usr/lib/swift) ;;
            *) within "$(expand "$file" "$path")" || fail "$relative: search path $path is outside the bundle" ;;
        esac
    done < <(rpaths "$file")

    if (( failures == before )); then
        ok "$relative  id=$identifier  entitlements: ${found:-none}"
    fi
done < <(machos "$app")
(( count > 0 )) || fail 'no Mach-O files found'
if [[ $kind == developerid ]]; then ok "team identifier $team"; fi

echo
echo 'Engine'
if ! codesign --verify --strict "$contents/Helpers/avo-vmm" 2>/dev/null; then
    fail 'the engine is missing or its signature does not verify, so it was not run'
elif answer=$(check_release_engine "$contents/Helpers/avo-vmm"); then
    ok "$answer"
else
    fail "$answer"
fi
if ! found=$(python3 -I "$here/avb-key.py" --app "$app" 2>&1); then
    fail "$found"
elif [[ -n $avb_digest && $found != "$avb_digest" ]]; then
    fail "the Android public key has SHA-256 $found, expected $avb_digest"
elif [[ -n $avb_digest ]]; then
    ok "Android public key $found, covered by the app's signature"
elif [[ $kind == developerid ]]; then
    fail "a release needs --avb-digest with the SHA-256 on record. This bundle has $found"
else
    warn "nobody said which Android public key to expect. This bundle has $found"
fi
key_digest=
if [[ $found =~ ^[0-9a-f]{64}$ ]]; then key_digest=$found; fi
# Everything outside the bundle can be edited by any program of this user, so the
# oldest Android that may start has to be in here. Info.plist is signed.
min_sequence=$(plist_integer "$contents/Info.plist" EmulatteMinimumImageSequence) || min_sequence=wrong
min_index=$(plist_integer "$contents/Info.plist" EmulatteMinimumRollbackIndex) || min_index=wrong
if [[ $min_sequence$min_index == missingmissing && $kind == adhoc && -z $want_sequence ]]; then
    warn 'Info.plist does not say which Android images are too old, so this build takes any'
elif [[ $min_sequence == missing || $min_index == missing ]]; then
    fail "Info.plist needs EmulatteMinimumImageSequence ($min_sequence) and EmulatteMinimumRollbackIndex ($min_index)"
elif ! problem=$(check_floors "$min_sequence" "$min_index"); then
    fail "the oldest Android in Info.plist makes no sense: $problem"
elif [[ -n $want_sequence && "$min_sequence $min_index" != "$want_sequence $want_index" ]]; then
    fail "the oldest Android is sequence $min_sequence and rollback index $min_index, expected $want_sequence and $want_index"
elif [[ -z $want_sequence && $kind == developerid ]]; then
    fail "a release needs --min-image-sequence and --min-rollback-index from its record. This bundle has $min_sequence and $min_index"
else
    ok "oldest Android: image sequence $min_sequence, rollback index $min_index"
fi
if [[ $kind == developerid ]]; then record+=(--require-record); fi
if [[ -z $newest ]] && (( ${#record[@]} )); then
    fail "a release needs --newest-release to check the download settings"
elif [[ -z $newest && $kind == adhoc ]]; then
    if ! answer=$(python3 -I -c '
import plistlib, sys
from xml.parsers.expat import ExpatError
try:
    info = plistlib.load(open(sys.argv[1], "rb"))
except (OSError, plistlib.InvalidFileException, ExpatError, ValueError, TypeError, OverflowError):
    sys.exit("Cannot read the app plist.")
if not isinstance(info, dict) or not isinstance(info.get("CFBundleShortVersionString"), str):
    sys.exit("CFBundleShortVersionString must be text.")
if not info.get("EmulatteImageManifestURL") or not info.get("EmulatteImagePublicKeys"):
    print("No Android download settings. This ad hoc app cannot download Android.")' "$contents/Info.plist" 2>&1); then
        fail "$answer"
    elif [[ -n $answer ]]; then
        warn "$answer"
    fi
elif [[ -n $newest && -n $key_digest && $min_sequence$min_index != *wrong* ]]; then
    if [[ $min_sequence == missing ]]; then min_sequence=1; fi
    if [[ $min_index == missing ]]; then min_index=0; fi
    version=$(plist_value "$contents/Info.plist" CFBundleShortVersionString) || version=unknown
    if answer=$(check_newest_release "$newest" "$version" "$key_digest" "$min_sequence" "$min_index" "$contents/Info.plist" \
        ${record[@]+"${record[@]}"}); then
        ok "$answer"
    else
        fail "$answer"
    fi
fi
# A developer engine starts any image. The usage text finds one under another
# name, also inside Sparkle.
while IFS= read -r -d '' file; do
    fail "${file#"$app/"}: a release must not carry the developer engine"
done < <(find "$app" -iname 'avo-vmm-dev*' -print0)
while IFS= read -r -d '' file; do
    [[ $file != "$contents/Helpers/avo-vmm" ]] || continue
    if grep -qaF 'usage: avo-vmm cuttlefish' "$file"; then fail "${file#"$app/"}: a second engine"; fi
done < <(find "$app" -type f -print0)

echo
echo 'Layout'
for file in Helpers/avo-vmm Resources/Renderer/lib64/libgfxstream_backend.dylib \
    Resources/Renderer/lib64/vulkan/libvulkan.dylib Resources/Renderer/lib64/vulkan/libMoltenVK.dylib \
    Resources/Renderer/lib64/vulkan/MoltenVK_icd.json Resources/Renderer/source.properties \
    Resources/Renderer/avo-layer/VkLayer_avo_native_astc.json \
    Resources/Renderer/avo-layer/libVkLayer_avo_native_astc.dylib; do
    [[ -s $contents/$file ]] || fail "missing Contents/$file"
done
while IFS= read -r -d '' link; do
    target=$(readlink "$link")
    if [[ $target == /* ]] || ! resolved=$(realpath "$link" 2>/dev/null) || [[ $resolved != "$app/"* ]]; then
        fail "${link#"$app/"} -> $target is not a relative link inside the bundle"
    fi
done < <(find "$app" -type l -print0)
while IFS= read -r -d '' file; do
    if grep -qaF -- "$HOME/" "$file"; then fail "${file#"$app/"}: contains a path into this user's home folder"; fi
done < <(find "$app" -type f -print0)
for key in NSMicrophoneUsageDescription NSCameraUsageDescription NSLocationUsageDescription NSLocalNetworkUsageDescription; do
    [[ -n $(plist_value "$contents/Info.plist" "$key") ]] || fail "Info.plist has no $key"
done
if feed=$(plist_value "$contents/Info.plist" SUFeedURL); then
    [[ $feed == https://* ]] || fail "the update feed $feed does not use https"
    [[ -n $(plist_value "$contents/Info.plist" SUPublicEDKey) ]] || fail 'there is an update feed and no SUPublicEDKey to check it with'
    for key in SURequireSignedFeed SUVerifyUpdateBeforeExtraction; do
        [[ $(plist_value "$contents/Info.plist" "$key") == true ]] || fail "there is an update feed and $key is not on"
    done
fi
if [[ $(plist_value "$contents/Info.plist" LSFileQuarantineEnabled) == true ]]; then
    fail 'LSFileQuarantineEnabled would quarantine every launcher the app writes'
fi
if [[ -n $(xattr -r "$app" 2>/dev/null | grep -F com.apple.quarantine || true) ]]; then
    warn 'the bundle carries com.apple.quarantine'
fi
# Without this the app can't use what is in the bundle. See Tools/Release/README.md.
if grep -qaF VK_ADD_LAYER_PATH "$contents/MacOS/Emulatte"; then
    ok 'the app names the bundled Vulkan layer to the engine'
elif [[ $kind == developerid ]]; then
    fail 'the app does not set VK_ADD_LAYER_PATH, so the engine cannot load its Vulkan layer'
else
    warn 'the app does not set VK_ADD_LAYER_PATH, so games lose the Vulkan layer. Build the app from the current source'
fi
ok "version $(plist_value "$contents/Info.plist" CFBundleShortVersionString), build $(plist_value "$contents/Info.plist" CFBundleVersion)"

echo
echo 'Licences'
for file in LICENSE NOTICE AvoPackages/LICENSE AvoPackages/NOTICE AvoPackages/README.md; do
    [[ -s $contents/Resources/$file ]] || fail "missing Contents/Resources/$file"
done
if [[ -n $sparkle && ! -s $contents/Resources/Licenses/Sparkle/LICENSE ]]; then fail 'missing the Sparkle licence'; fi
if out=$(python3 -I "$here/check-licenses.py" --renderer-sources "$root/Tools/Engine/renderer.sources" \
    --renderer-properties "$contents/Resources/Renderer/source.properties" \
    "$contents/Resources/Licenses" 2>&1); then
    ok "$out"
else
    fail "$out"
fi

echo
echo 'Gatekeeper'
verdict=$(spctl --assess --type execute --verbose=2 "$app" 2>&1) && accepted=yes || accepted=
source=$(sed -n 's/^source=//p' <<< "$verdict")
if [[ $(spctl --status 2>&1) != 'assessments enabled' ]]; then
    if [[ -n $notarized ]]; then
        fail 'Gatekeeper assessments are off on this Mac, so --notarized proves nothing. Run it on a Mac with them on.'
    else
        warn 'Gatekeeper assessments are off on this Mac, so spctl says nothing'
    fi
elif [[ $kind == adhoc ]]; then
    if [[ -z $accepted ]]; then ok 'spctl rejects it, as expected for ad hoc'; else fail "spctl accepted an ad hoc build: $verdict"; fi
elif [[ -n $accepted && $source == 'Notarized Developer ID' ]]; then
    ok 'spctl accepts it: Notarized Developer ID'
elif [[ -z $accepted && $source == 'Unnotarized Developer ID' && -z $notarized ]]; then
    ok 'spctl rejects it: Unnotarized Developer ID, as expected before notarize.sh'
else
    fail "unexpected spctl verdict: $verdict"
fi
if [[ -n $notarized ]]; then
    if xcrun stapler validate "$app" >/dev/null 2>&1; then ok 'ticket is stapled'; else fail 'no stapled ticket'; fi
fi

echo
if (( failures )); then
    echo "$failures check(s) failed."
    exit 1
fi
echo "All checks passed for this $kind build."
