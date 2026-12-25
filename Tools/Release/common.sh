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
# release engine from before verified boot doesn't check images either, so ask
# for that feature too. This runs the engine.
check_release_engine() {
    local answer features
    answer=$("$1" --version </dev/null 2>/dev/null) || answer=
    if [[ $answer =~ ^avo-vmm\ [^[:space:]]+\ release$ ]]; then
        features=$("$1" --features </dev/null 2>/dev/null) || features=
        if [[ " $features " != *' verified-boot '* ]]; then
            echo "$1 does not verify images before it starts them. Build the engine from the current patches with Tools/Engine/build-avo-vmm.sh."
            return 1
        fi
        echo "$answer, verifies images"
    else
        echo "$1 is not a release engine. It answers \"${answer:-nothing}\" to --version. Run Tools/Engine/build-avo-vmm.sh without --dev."
        return 1
    fi
}

# Replace an earlier output only if it is one of our app bundles.
check_replaceable_app() {
    [[ -e $1 || -L $1 ]] || return 0
    [[ ! -L $1 && -d $1 && $(plist_value "$1/Contents/Info.plist" CFBundleIdentifier) == org.local.emulatte ]] ||
        die "Refusing to replace an unrelated item at $1"
}
