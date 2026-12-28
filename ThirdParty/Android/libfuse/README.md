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
