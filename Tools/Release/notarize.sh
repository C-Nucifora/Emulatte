#!/bin/bash
# Send a signed app or disk image to Apple's notary service and staple the
# ticket. It never prompts: without stored credentials it stops with a message.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=Tools/Release/common.sh
source "$here/common.sh"

usage() {
    cat >&2 <<EOF
Usage: $0 --keychain-profile NAME Emulatte.app|Emulatte.dmg
       $0 --key AuthKey.p8 --key-id ID --issuer UUID Emulatte.app|Emulatte.dmg
NOTARY_PROFILE stands in for --keychain-profile.
EOF
    exit 2
}

profile=${NOTARY_PROFILE-} key='' key_id='' issuer='' target=''
while (( $# )); do
    case $1 in
        --keychain-profile | --key | --key-id | --issuer)
            (( $# >= 2 )) || usage
            case $1 in
                --keychain-profile) profile=$2 ;;
                --key) key=$2 ;;
                --key-id) key_id=$2 ;;
                --issuer) issuer=$2 ;;
            esac
            shift 2
            ;;
        -*) usage ;;
        *) [[ -z $target ]] || usage; target=$1; shift ;;
    esac
done
[[ -n $target ]] || usage

# Everything that can be checked locally comes before the keychain or the network.
if [[ -n $key$key_id$issuer ]]; then
    [[ -n $key && -n $key_id && -n $issuer ]] || die 'An API key needs --key, --key-id and --issuer together.'
    [[ -f $key && -r $key ]] || die "Cannot read the API key file $key"
    credentials=(--key "$key" --key-id "$key_id" --issuer "$issuer")
elif [[ -n $profile ]]; then
    credentials=(--keychain-profile "$profile")
else
    die "No notary credentials. Store them once with
  xcrun notarytool store-credentials emulatte-notary --apple-id YOU --team-id TEAMID
then pass --keychain-profile emulatte-notary."
fi
case $target in
    *.app) [[ -d $target ]] || die "No app at $target"; type=execute ;;
    *.dmg) [[ -f $target ]] || die "No disk image at $target"; type=open ;;
    *) usage ;;
esac
kind=$(signing_kind "$target")
[[ $kind == developerid ]] ||
    die "$target is $kind. Notarization needs a Developer ID Application signature and a secure timestamp."
codesign --verify --deep --strict "$target" || die "$target does not pass codesign."
info=$(codesign -dvv "$target" 2>&1)
grep -q '^Timestamp=' <<< "$info" || die "$target has no secure timestamp. Sign it again with --timestamp."
if [[ $type == execute ]]; then
    grep -Eq '^CodeDirectory .*\(.*runtime.*\)' <<< "$info" || die "$target lacks the hardened runtime."
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/notarize.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
upload=$target
if [[ $type == execute ]]; then
    upload="$work/upload.zip"
    ditto -c -k --keepParent "$target" "$upload"
fi

if ! xcrun notarytool submit "$upload" "${credentials[@]}" --wait --output-format json \
    </dev/null > "$work/result.json"; then
    cat "$work/result.json" >&2
    die 'notarytool could not submit. Check the credentials and the network.'
fi
status=$(plist_value "$work/result.json" status) || status=unknown
id=$(plist_value "$work/result.json" id) || id=
if [[ $status != Accepted ]]; then
    if [[ -n $id ]]; then xcrun notarytool log "$id" "${credentials[@]}" </dev/null >&2 || true; fi
    die "Apple answered $status for submission $id."
fi
echo "Accepted, submission $id"
if [[ -n $id ]]; then
    # Accepted uploads can still carry warnings.
    xcrun notarytool log "$id" "${credentials[@]}" </dev/null || true
fi

xcrun stapler staple "$target"
xcrun stapler validate "$target"
if [[ $type == execute ]]; then
    spctl --assess --type execute --verbose=2 "$target"
else
    spctl --assess --type open --context context:primary-signature --verbose=2 "$target"
fi
echo "Notarized and stapled $target"
