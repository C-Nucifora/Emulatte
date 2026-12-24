#!/bin/bash
# Write and sign Sparkle's appcast for a folder of release disk images.
# The EdDSA key comes from a file, never from the keychain, so nothing prompts.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=Tools/Release/common.sh
source "$here/common.sh"

usage() {
    echo "Usage: $0 --sparkle-bin DIR --key-file FILE --url-prefix https://host/path/ RELEASES_DIR" >&2
    exit 2
}

bin='' key='' prefix='' releases=''
while (( $# )); do
    case $1 in
        --sparkle-bin | --key-file | --url-prefix)
            (( $# >= 2 )) || usage
            case $1 in
                --sparkle-bin) bin=$2 ;;
                --key-file) key=$2 ;;
                --url-prefix) prefix=$2 ;;
            esac
            shift 2
            ;;
        -*) usage ;;
        *) [[ -z $releases ]] || usage; releases=$1; shift ;;
    esac
done
[[ -n $bin && -n $key && -n $prefix && -n $releases ]] || usage
[[ -x $bin/generate_appcast ]] || die "No generate_appcast in $bin. Use the bin folder of a Sparkle release."
[[ -f $key && -r $key ]] || die "No update signing key at $key"
mode=$(stat -f '%Lp' "$key")
[[ $mode == 600 || $mode == 400 ]] || die "$key is readable by others (mode $mode). Run chmod 600 on it."
[[ $prefix == https://*/ ]] || die 'The URL prefix must start with https:// and end with a slash.'
[[ -d $releases ]] || die "No folder at $releases"
compgen -G "$releases/*.dmg" >/dev/null || die "No disk images in $releases"

"$bin/generate_appcast" --ed-key-file "$key" --download-url-prefix "$prefix" "$releases" </dev/null

feed="$releases/appcast.xml"
[[ -s $feed ]] || die 'generate_appcast wrote no appcast.xml.'
xmllint --noout "$feed"
# generate_appcast leaves an archive unsigned when the key does not match the
# app's SUPublicEDKey. Sparkle would refuse that update.
enclosures=$(grep -c '<enclosure ' "$feed" || true)
signed=$(grep -c '<enclosure [^>]*sparkle:edSignature=' "$feed" || true)
(( enclosures > 0 && enclosures == signed )) ||
    die "$signed of $enclosures downloads in $feed are signed. Check that the key matches SUPublicEDKey."
# package.sh sets SURequireSignedFeed, so an app would ignore a feed without this block.
# generate_appcast adds it only if a disk image holds an app with that setting.
grep -q '^<!-- sparkle-signatures:' "$feed" ||
    die "$feed itself is not signed. Package the app with --update-public-key and the matching key."
echo "Wrote $feed with $enclosures signed download(s)"
