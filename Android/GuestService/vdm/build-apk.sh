#!/bin/bash
# Build an unsigned userdebug update, including the JNI libraries Soong may install separately.
set -euo pipefail
guest=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?usage: build-apk.sh output.apk}
: "${PLATFORM_CP:?set PLATFORM_CP to the platform and annotation jars}"
: "${ANDROID_JAR:?set ANDROID_JAR to the public SDK android.jar}"
: "${GFXSTREAM:?set GFXSTREAM to platform/hardware/google/gfxstream}"
: "${SYSTEM_CORE:?set SYSTEM_CORE to platform/system/core}"
work=$(mktemp -d "${TMPDIR:-/tmp}/vdm-apk.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/classes"
# Sorted inputs and fixed archive times make two builds of one commit identical.
find "$guest/src" -name '*.java' -print0 | LC_ALL=C sort -z | xargs -0 javac --release 17 \
    -encoding UTF-8 -Xlint:all -Werror -cp "$PLATFORM_CP:$ANDROID_JAR" -d "$work/classes"
mapfile -t classes < <(find "$work/classes" -name '*.class' | LC_ALL=C sort)
d8 --min-api 36 --lib "$ANDROID_JAR" --output "$work" "${classes[@]}"

flags=(-Wall -Wextra -Werror -O2 -fPIC -shared "-Wl,-z,defs,-z,relro,-z,now,-z,max-page-size=16384")
aarch64-linux-android35-clang "${flags[@]}" "$guest/jni/vsock_peer.c" \
    -Wl,-soname,libplayerguest_jni.so -o "$work/libplayerguest_jni.so"
aarch64-linux-android35-clang++ "${flags[@]}" -std=c++17 -fno-exceptions -static-libstdc++ \
    -I"$GFXSTREAM/guest/gralloc_cb/include" -I"$SYSTEM_CORE/libcutils/include" \
    "$guest"/jni/vdm/*.cpp -landroid -lmediandk -lnativewindow -ldl -llog \
    -Wl,-soname,libplayer_vdm_jni.so -o "$work/libplayer_vdm_jni.so"

# These two manifests have no overlapping declarations. Soong uses its manifest merger.
python3 - "$guest" "$work" <<'PY'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

guest, work = map(Path, sys.argv[1:])
ET.register_namespace("android", "http://schemas.android.com/apk/res/android")
base = ET.parse(guest / "AndroidManifest.xml")
base.getroot()[:0] = list(ET.parse(guest / "vdm/AndroidManifest.xml").getroot())
base.write(work / "AndroidManifest.xml", encoding="utf-8", xml_declaration=True)
PY
aapt2 link -I "$ANDROID_JAR" --manifest "$work/AndroidManifest.xml" \
    --min-sdk-version 37 --target-sdk-version 37 --version-code 37 --version-name vdm \
    -o "$work/base.apk"
python3 - "$work" <<'PY'
from pathlib import Path
import sys
import zipfile

work = Path(sys.argv[1])
with zipfile.ZipFile(work / "base.apk", "a") as apk:
    entries = [("classes.dex", work / "classes.dex")]
    entries += [("lib/arm64-v8a/" + so.name, so) for so in sorted(work.glob("*.so"))]
    for name, path in entries:
        # Stored, so Android can map the libraries from the APK.
        info = zipfile.ZipInfo(name, date_time=(2009, 1, 1, 0, 0, 0))
        info.external_attr = 0o644 << 16
        apk.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_STORED)
PY
zipalign -f -P 16 4 "$work/base.apk" "$out"
