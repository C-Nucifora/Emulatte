# libfuse in MediaProvider

`MediaProvider.apk` contains `libfuse.so`. The
[manifest for Android CI build 17174557](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/manifest_17174557.xml)
pins
[external/libfuse at bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/).

[LICENSE](LICENSE) and [LGPL2.txt](LGPL2.txt) reproduce the
[project licence](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/LICENSE)
and the [LGPL 2.1 text](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/LGPL2.txt)
verbatim, including the nine form feeds in `LGPL2.txt`.

[NOTICE](NOTICE) covers the 14 C files in
[Android.bp](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/Android.bp#94),
all eight headers in [include/](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/include/),
[lib/fuse_i.h](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/lib/fuse_i.h),
[lib/fuse_misc.h](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/lib/fuse_misc.h)
and [lib/mount_util.h](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/lib/mount_util.h).

To reproduce the entries, sort the paths in byte order. Print each path
on its own line, then copy the file from line 1 through the first line
containing only `*/`, including its newline. Leave a blank line between
entries. This keeps the SPDX line and the full BSD-2-Clause option in
[fuse_kernel.h](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/include/fuse_kernel.h#1).
The 25 excerpts alone, joined without separators, total 7,489 bytes.
Their SHA-256 is `707c1fb0f37730503ec57f5479990dfd3fcfa877f3ee2bd4c5d5086c5a5863ea`.

The project licence names LGPL 2.1 for the library and its headers.
The C files say LGPLv2. These copies are for review. Before distribution,
confirm which terms apply, provide the corresponding source and verify
that recipients can run MediaProvider with a modified `libfuse.so` in the
signed image.

## Check a replacement library

Start with Android's libfuse tree. Its [build rule](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/Android.bp#50)
sets `FUSE_USE_VERSION=317`. The [JNI wrapper](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/09e526d23570781660a430bcde6ddabb11c8eb5f/jni/Android.bp#65)
uses 312 and [writes private session fields](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/09e526d23570781660a430bcde6ddabb11c8eb5f/jni/FuseDaemon.cpp#2755).
In the original and test-signed images, all 32 versioned FUSE imports
in the wrapper resolve to library exports. They include Android's
`fuse_passthrough_enable` and `fuse_reply_canonical_path` under `FUSE_3.7`.
Matching symbol names alone cannot verify the session layout.

Use the [player source build](../../../Android/Image/README.md#source-revisions).
Build a control first. Then add a unique marker to an existing libfuse
debug message, leave the interface unchanged and repeat the build.
For each run, after selecting `aosp_player_cf_arm64-cp4a-user`, run
`m com.android.mediaprovider deapexer` followed by `m dist`. Save the
manifest, patches, build number and the compile, link and packaging commands.
Check that Soong actually selected the modified sources.

Set `archive` to the target-files ZIP and `work` to a new private directory
for each build. On the CP4A phone, inspect the packaged libraries as follows.

```sh
set -eu
tools="$ANDROID_HOST_OUT/bin"
apex=com.android.mediaprovider.apex
unzip -p "$archive" "SYSTEM/apex/$apex" > "$work/$apex"
cmp "$work/$apex" "$ANDROID_PRODUCT_OUT/system/apex/$apex"
"$tools/deapexer" --debugfs_path "$tools/debugfs_static" \
  --fsckerofs_path "$tools/fsck.erofs" extract "$work/$apex" "$work/payload"
apk="$work/payload/priv-app/MediaProvider@CP4A.261205.010/MediaProvider.apk"
for lib in libfuse.so libfuse_jni.so; do
    unzip -p "$apk" "lib/arm64-v8a/$lib" > "$work/$lib"
    sha256sum "$work/$lib"
    readelf --dyn-syms --wide "$work/$lib" > "$work/$lib.symbols"
done
readelf -d "$work/libfuse_jni.so" | grep -F 'Shared library: [libfuse.so]'
```

Check that only the changed library contains the marker and its hash
matches the input to the APK packaging step. Compare versioned imports
and exports across builds. Repeat the extraction on the signed image.
With recipient-controlled keys, sign the nested APK, APEX and verified
boot images and test storage reads and writes on a fresh instance.
We have checked the original APK and its test-signed copy. The modified
source build and boot test are still pending.
