#!/bin/bash
# Build, sign and check the Gate 2 update APK on Linux.
#
# Needs JDK 21, git, curl and python3. ANDROID_HOME must hold Build Tools 37.0.0,
# platform android-37.0 and NDK 28.2.13676358, which is r28c. Install them with
#   sdkmanager "build-tools;37.0.0" "platforms;android-37.0" "ndk;28.2.13676358"
#
# The signing key is the AOSP development platform key that Google publishes with the
# source. Anyone can sign with it. Use the APK on a disposable userdebug guest only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: build-gate-apk.sh output-folder}
: "${ANDROID_HOME:?set ANDROID_HOME to an Android SDK}"
tag=android-17.0.0_r2
aosp=https://android.googlesource.com/platform
maven=https://repo.maven.apache.org/maven2
signer=c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8
name=EmulatteGuestService-vdm.apk

for tool in build-tools/37.0.0/aapt2 platforms/android-37.0/android.jar \
    ndk/28.2.13676358/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android35-clang; do
    test -e "$ANDROID_HOME/$tool" || { echo "missing $ANDROID_HOME/$tool" >&2; exit 2; }
done
export PATH="$ANDROID_HOME/build-tools/37.0.0:$ANDROID_HOME/ndk/28.2.13676358/toolchains/llvm/prebuilt/linux-x86_64/bin:$PATH"
export ANDROID_JAR="$ANDROID_HOME/platforms/android-37.0/android.jar"

work=$(mktemp -d "${TMPDIR:-/tmp}/vdm-gate-apk.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$out"

# Some networks refuse these hosts through their proxy, so the second try goes direct.
direct() {
    "$@" || env -u HTTPS_PROXY -u https_proxy -u ALL_PROXY -u all_proxy "$@"
}

# download name sha256 url
download() {
    direct curl -fsSL --retry 3 "$3" -o "$work/$1"
    echo "$2  $work/$1" | sha256sum -c - >/dev/null || { echo "bad digest for $3" >&2; exit 1; }
}

# headers project commit path. Takes one path of one platform project at the tag.
headers() {
    git init -q "$work/$1"
    direct git -C "$work/$1" fetch -q --depth=1 --filter=blob:none "$aosp/$1" "refs/tags/$tag"
    test "$(git -C "$work/$1" rev-parse 'FETCH_HEAD^{commit}')" = "$2" ||
        { echo "$1 is not at $2 for $tag" >&2; exit 1; }
    direct git -C "$work/$1" checkout -q FETCH_HEAD -- "$3"
}

if test -z "${GFXSTREAM:-}"; then
    headers hardware/google/gfxstream 84e9068946c804d3424dd0ddb4e1e211f7c19183 \
        guest/gralloc_cb/include
    export GFXSTREAM="$work/hardware/google/gfxstream"
fi
if test -z "${SYSTEM_CORE:-}"; then
    headers system/core f27a8b52f9bf2b6c185c244ea0d7373df6ecfd8a \
        libcutils/include/cutils/native_handle.h
    export SYSTEM_CORE="$work/system/core"
fi

download platform.jar 60f983b8bf180fa0790596c22a130c79ecf18b6d991b719de23100d4d6ff61a1 \
    "$maven/org/robolectric/android-all/17-robolectric-16653203/android-all-17-robolectric-16653203.jar"
download annotations.jar 261fb7c0210858500bab66d34354972a75166ab4182add283780b05513d6ec4a \
    https://dl.google.com/dl/android/maven2/androidx/annotation/annotation/1.5.0/annotation-1.5.0.jar
download kotlin.jar 858b902696da9cf585ab9d98ffc1c2712269828354dfe9107e3711b084a36468 \
    "$maven/org/jetbrains/kotlin/kotlin-stdlib/1.9.24/kotlin-stdlib-1.9.24.jar"
export PLATFORM_CP="$work/platform.jar:$work/annotations.jar:$work/kotlin.jar"

# Gitiles serves files as Base64 text. The digests are of that text.
security="$aosp/build/+/refs/tags/$tag/target/product/security"
download platform.x509.pem.b64 ba0b78ab00daabcde5ca81c0234955bc8d191291d9d7cc308b418d2707ef879f \
    "$security/platform.x509.pem?format=TEXT"
download platform.pk8.b64 91c51f84129934f36842d838964dca31afafbfa4ad81c9cd893f3ef93657d51f \
    "$security/platform.pk8?format=TEXT"
base64 -d "$work/platform.x509.pem.b64" > "$work/platform.x509.pem"
base64 -d "$work/platform.pk8.b64" > "$work/platform.pk8"

"$here/build-apk.sh" "$work/unsigned.apk"
apk="$out/$name"
apksigner sign --key "$work/platform.pk8" --cert "$work/platform.x509.pem" \
    --v4-signing-enabled false --out "$apk" "$work/unsigned.apk"

# The label before the digest names the signature scheme, which depends on the SDK levels.
apksigner verify --print-certs "$apk" > "$out/signer.txt"
test "$(sed -n 's/.*certificate SHA-256 digest: //p' "$out/signer.txt")" = "$signer" ||
    { echo 'the APK needs one signer, the development platform certificate' >&2; exit 1; }
zipalign -c -P 16 4 "$apk"

aapt2 dump badging "$apk" > "$out/badging.txt"
require() {
    grep -Fq -- "$1" "$out/badging.txt" || { echo "badging lacks: $1" >&2; exit 1; }
}
require "package: name='org.local.emulatte.guest' versionCode='37' versionName='vdm'"
require "minSdkVersion:'37'"
require "targetSdkVersion:'37'"
require "native-code: 'arm64-v8a'"
for permission in REQUEST_COMPANION_SELF_MANAGED REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING \
    CREATE_VIRTUAL_DEVICE ADD_TRUSTED_DISPLAY CAPTURE_SECURE_VIDEO_OUTPUT \
    START_ACTIVITIES_FROM_BACKGROUND; do
    require "uses-permission: name='android.permission.$permission'"
done
require "uses-feature-not-required: name='android.software.companion_device_setup'"

# Android maps both libraries straight from the APK when they are stored and page aligned.
python3 - "$apk" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as apk:
    for library in ("libplayerguest_jni.so", "libplayer_vdm_jni.so"):
        info = apk.getinfo("lib/arm64-v8a/" + library)
        if info.compress_type != zipfile.ZIP_STORED:
            raise SystemExit(f"{library} is compressed")
        apk.fp.seek(info.header_offset + 26)
        name, extra = (int.from_bytes(apk.fp.read(2), "little") for _ in range(2))
        if (info.header_offset + 30 + name + extra) % 16384:
            raise SystemExit(f"{library} does not start on a 16 KiB boundary")
        if apk.read(info)[:4] != b"\x7fELF":
            raise SystemExit(f"{library} is not an ELF file")
PY

(cd "$out" && sha256sum "$name" > "$name.sha256")
git -C "$here" rev-parse HEAD > "$out/source-commit.txt" 2>/dev/null || true
echo "Built $apk"
cat "$out/$name.sha256"
