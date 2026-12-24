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

# Replace an earlier output only if it is one of our app bundles.
check_replaceable_app() {
    [[ -e $1 || -L $1 ]] || return 0
    [[ ! -L $1 && -d $1 && $(plist_value "$1/Contents/Info.plist" CFBundleIdentifier) == org.local.emulatte ]] ||
        die "Refusing to replace an unrelated item at $1"
}
