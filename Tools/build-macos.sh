#!/bin/bash
# Make a local, self-contained development app. The VM engine and Android
# disk images are explicitly selected in the app and stay outside the bundle.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
# shellcheck source=/dev/null
source Tools/Release/version
if [[ $(uname -sm) != 'Darwin arm64' ]]; then
    echo 'Run this build on an Apple silicon Mac.' >&2
    exit 1
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/player.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
scratch="${SWIFT_BUILD_PATH:-$root/.build}"
options=(--configuration release --scratch-path "$scratch" -Xswiftc -warnings-as-errors)
swift build "${options[@]}"
bin=$(swift build "${options[@]}" --show-bin-path)
app="$work/Emulatte.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/AvoPackages" "$work/AppIcon.iconset"
cp "$bin/Emulatte" "$app/Contents/MacOS/"
cp macOS/Bundle/Info.plist "$app/Contents/"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$app/Contents/Info.plist"
cp LICENSE NOTICE "$app/Contents/Resources/"
cp ThirdParty/AvoPackages/{LICENSE,NOTICE,README.md} "$app/Contents/Resources/AvoPackages/"
swift macOS/Bundle/Icon.swift "$work/AppIcon.iconset"
iconutil --convert icns "$work/AppIcon.iconset" --output "$app/Contents/Resources/AppIcon.icns"
# SwiftPM leaves a binary dependency's framework beside the program.
if [[ -d "$bin/Sparkle.framework" ]]; then
    mkdir -p "$app/Contents/Frameworks"
    ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
    install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/Emulatte"
fi
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
mkdir -p build
out="$root/build/Emulatte.app"
if [[ -e "$out" || -L "$out" ]]; then
    if [[ -L "$out" || ! -d "$out" || ! -f "$out/Contents/Info.plist" ||
        $(plutil -extract CFBundleIdentifier raw "$out/Contents/Info.plist") != org.local.emulatte ]]; then
        echo "Refusing to replace an unrelated item at $out" >&2
        exit 1
    fi
    mv "$out" "$work/previous.app"
fi
if ! mv "$app" "$out"; then
    if [[ -d "$work/previous.app" ]]; then mv "$work/previous.app" "$out"; fi
    exit 1
fi
printf 'Built %s\n' "$out"
