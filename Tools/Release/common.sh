# shellcheck shell=bash
# Shared by the release scripts. Source it, don't run it.

die() {
    echo "$*" >&2
    exit 1
}

# True for a thin 64-bit or universal Mach-O file.
is_macho() {
    case $(head -c 4 "$1" 2>/dev/null | xxd -p) in
        cffaedfe | cafebabe | cafebabf) return 0 ;;
        *) return 1 ;;
    esac
}

# Prints every Mach-O file under a directory, one per line. Symlinks are skipped.
machos() {
    local file
    find "$1" -type f -print0 | while IFS= read -r -d '' file; do
        if is_macho "$file"; then printf '%s\n' "$file"; fi
    done
}

# Prints adhoc, developerid, other or unsigned for a signed path.
signing_kind() {
    local info
    if ! info=$(codesign -dvv "$1" 2>&1); then
        echo unsigned
    elif grep -qx 'Signature=adhoc' <<< "$info"; then
        echo adhoc
    elif grep -q '^Authority=Developer ID Application:' <<< "$info"; then
        echo developerid
    else
        echo other
    fi
}

# Prints a value, or nothing and fails. plutil can report a missing key on
# standard output, which would pass for a value.
plist_value() {
    local value
    value=$(plutil -extract "$2" raw -o - "$1" 2>/dev/null) || return 1
    printf '%s\n' "$value"
}

# Asks an engine what it is and fails unless it is a release one, such as
# "avo-vmm 0.1.0 release". The file name proves nothing. A developer engine keeps
# the serial console, obeys the debug ramdisk and starts unsigned images. A
# release engine from before verified boot doesn't check images either, and one
# without min-rollback takes older ones. Also require the engine to block local
# network access by default and support starting and updating an instance.
# This runs the engine.
check_release_engine() {
    local answer features word reason
    answer=$("$1" --version </dev/null 2>/dev/null) || answer=
    if [[ $answer =~ ^avo-vmm\ [^[:space:]]+\ release$ ]]; then
        features=$("$1" --features </dev/null 2>/dev/null) || features=
        for word in verified-boot min-rollback local-network-guard instance-state updates-in-place; do
            if [[ " $features " != *" $word "* ]]; then
                case $word in
                    local-network-guard) reason="Android apps could reach the local network without permission." ;;
                    instance-state) reason="Emulatte cannot start Android with this engine." ;;
                    updates-in-place) reason="Emulatte cannot update existing Android instances with this engine." ;;
                    *) reason="The engine can start images it should refuse." ;;
                esac
                echo "$1 does not list $word. $reason Rebuild the engine with Tools/Engine/build-avo-vmm.sh."
                return 1
            fi
        done
        echo "$answer, verifies images"
    else
        echo "$1 is not a release engine. It answers \"${answer:-nothing}\" to --version. Run Tools/Engine/build-avo-vmm.sh without --dev."
        return 1
    fi
}

# Fails if an app would refuse the newest image release. Then nothing could start
# and nothing could be installed. Takes the manifest, the app's version, the
# Android key digest, sequence and rollback floors, and the app plist.
# Only packaging passes settings to write to the staged copy.
check_newest_release() {
    local answer
    if ! answer=$(python3 -I -B "$(dirname "${BASH_SOURCE[0]}")/image-package.py" fits "$1" --app-version "$2" --avb-digest "$3" \
        --minimum-sequence "$4" --minimum-rollback-index "$5" --info-plist "$6" "${@:7}" 2>&1); then
        echo "The app would refuse its own newest image release. $answer"
        return 1
    fi
    echo "$answer"
}

# Prints a whole number from a plist, "missing", or "wrong" for any other type.
# plutil prints the text "5" and the number 5 the same way, and the app doesn't.
plist_integer() {
    python3 -I -c '
import plistlib, sys
from xml.parsers.expat import ExpatError
try:
    value = plistlib.load(open(sys.argv[1], "rb")).get(sys.argv[2])
except (OSError, plistlib.InvalidFileException, ExpatError, ValueError, TypeError, OverflowError, AttributeError):
    sys.exit("Cannot read the app plist.")
print("missing" if value is None else value if type(value) is int else "wrong")' "$1" "$2"
}

# Checks the oldest image sequence and rollback index that an app takes. Prints
# what is wrong and fails. 2^53 is the most an image manifest can hold. A rollback
# index counts seconds from 1970, so a small one means that the two are swapped.
check_floors() {
    local value
    for value in "$1" "$2"; do
        if [[ ! $value =~ ^[1-9][0-9]{0,15}$ ]] || (( value > 9007199254740992 )); then
            echo "\"$value\" is not a whole number from 1 to 9007199254740992."
            return 1
        fi
    done
    if (( $2 < 1000000000 || $1 >= $2 )); then
        echo "Sequence $1 and rollback index $2 look swapped. The index comes from the facts file of the images, such as 1796428801."
        return 1
    fi
}

# Replace an earlier output only if it is one of our app bundles.
check_replaceable_app() {
    [[ -e $1 || -L $1 ]] || return 0
    [[ ! -L $1 && -d $1 && $(plist_value "$1/Contents/Info.plist" CFBundleIdentifier) == org.local.emulatte ]] ||
        die "Refusing to replace an unrelated item at $1"
}
