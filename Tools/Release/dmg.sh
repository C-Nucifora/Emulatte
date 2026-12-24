#!/bin/bash
# Make a compressed disk image of the packaged app. Never prompts for anything.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=Tools/Release/common.sh
source "$here/common.sh"

usage() {
    echo "Usage: $0 (--identity 'Developer ID Application: ...' | --adhoc) [--output FILE.dmg] Emulatte.app" >&2
    exit 2
}

identity='' adhoc='' out='' app=''
while (( $# )); do
    case $1 in
        --identity) (( $# >= 2 )) || usage; identity=$2; shift 2 ;;
        --adhoc) adhoc=yes; shift ;;
        --output) (( $# >= 2 )) || usage; out=$2; shift 2 ;;
        -*) usage ;;
        *) [[ -z $app ]] || usage; app=$1; shift ;;
    esac
done
[[ -n $app ]] || usage
if [[ -n $identity && -n $adhoc ]] || [[ -z $identity && -z $adhoc ]]; then
    die 'Pass --identity with a Developer ID Application certificate, or --adhoc for a test image.'
fi
[[ -f $app/Contents/Info.plist ]] || die "No app bundle at $app"
codesign --verify --deep --strict "$app" || die "$app does not pass codesign. Run package.sh."
if [[ -n $identity ]]; then
    [[ $identity != - ]] || die 'Use --adhoc for a test image.'
    [[ $(signing_kind "$app") == developerid ]] ||
        die "$app is not signed with Developer ID. Run package.sh --identity first."
    # Look before building. codesign fails on a missing identity, but only at the end.
    identities=$(security find-identity -v -p codesigning </dev/null)
    grep -qF -- "$identity" <<< "$identities" ||
        die "No signing identity matches \"$identity\" in your keychain."
fi
version=$(plist_value "$app/Contents/Info.plist" CFBundleShortVersionString)
if [[ -z $out ]]; then out="$(dirname "$app")/Emulatte-$version.dmg"; fi
[[ $out == *.dmg ]] || die 'The output name must end in .dmg.'
[[ ! -e $out && ! -L $out ]] || die "$out already exists. Move it away first."

mkdir -p "$(dirname "$out")"
work=$(mktemp -d "$(dirname "$out")/.dmg.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
ditto "$app" "$work/root/Emulatte.app"
ln -s /Applications "$work/root/Applications"
hdiutil create -quiet -volname Emulatte -fs HFS+ -format UDZO -srcfolder "$work/root" "$work/image.dmg" </dev/null
if [[ -n $identity ]]; then
    codesign --sign "$identity" --timestamp --identifier org.local.emulatte.dmg "$work/image.dmg" </dev/null
    codesign --verify --strict "$work/image.dmg"
fi
hdiutil verify -quiet "$work/image.dmg" </dev/null
# mv -n reports success on macOS when it skips an existing file.
mv -n "$work/image.dmg" "$out" || true
[[ ! -e $work/image.dmg ]] || die "Could not move the disk image to $out. Something may have appeared there. Try again."
echo "Made $out"
if [[ -n $adhoc ]]; then
    echo 'This test image is unsigned. Gatekeeper will refuse it on any Mac that downloads it.'
fi
