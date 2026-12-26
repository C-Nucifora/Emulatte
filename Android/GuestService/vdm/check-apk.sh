#!/bin/bash
# Verify the development update and save its evidence beside the APK.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: check-apk.sh output-folder}
signer=c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8
name=EmulatteGuestService-vdm.apk
apk="$out/$name"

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
    CREATE_VIRTUAL_DEVICE ADD_TRUSTED_DISPLAY SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE \
    CAPTURE_VIDEO_OUTPUT START_ACTIVITIES_FROM_BACKGROUND; do
    require "uses-permission: name='android.permission.$permission'"
done
require "uses-feature-not-required: name='android.software.companion_device_setup'"

if grep -Eq 'CAPTURE_SECURE_VIDEO_OUTPUT|RECORD_SENSITIVE_CONTENT|REQUEST_COMPANION_PROFILE_APP_STREAMING' "$out/badging.txt"; then
    echo 'capture exemptions must stay out of the guest' >&2
    exit 1
fi

# Android maps both libraries straight from the APK when they are stored and page aligned.
python3 -B - "$apk" <<'PY'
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
git -C "$here" rev-parse HEAD > "$out/source-commit.txt"
echo "Built $apk"
cat "$out/$name.sha256"
