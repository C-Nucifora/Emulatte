# strace in Microdroid

[Android CI build 17174557](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1)
includes strace in the [phone's debug packages](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/target/product/base_system.mk#607)
and in Microdroid. The release tool [removes the phone copy](../../../../Android/Image/release/removed.txt)
at `SYSTEM/bin/strace`. The full [arm64 build](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/apex/Android.bp#103)
includes `etc/fs/microdroid.img` in `com.android.virt.apex`.
[Microdroid's utility list](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/microdroid/Android.bp#5)
adds strace to the [system image](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/microdroid/Android.bp#113)
as `system/bin/strace`.

The two executables in the CI target files match byte for byte. The
[phone inventory](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/installed-files.json)
confirms the size and hash. Both AArch64 executables have 863,344 bytes,
ELF build ID
`cd8e6c86b03b3cec64f9176f64e15ca0` and SHA-256
`14f75d2f37242dea813e2739b7a2eff72d5a10120161d8764c1177b26b980666`.

## Credits

The [build manifest](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/manifest_17174557.xml)
pins [external/strace](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/).
The [configuration](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/config.h#1708)
sets version 4.25. [Android.bp](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/Android.bp#15)
selects `COPYING` as the licence text. These files preserve the original bytes.

| File | Android source | SHA-256 |
| --- | --- | --- |
| [COPYING](COPYING) | [1,804 bytes](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/COPYING) | `df862ba273812c589fd69acc74197a25d38c5295baccab00a62d39d1894c0253` |
| [CREDITS](CREDITS) | [9,465 bytes](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/CREDITS) | `3d0ef1157c7407a2cd744c20887d127cda8f556359d87eb6dd31bf26e82b3c74` |

The stock `SYSTEM/etc/NOTICE.xml.gz` maps content ID
`6ddb91734b9c705f3e87362e97e5f64b` only to `/system/bin/strace`.
The same ID appears in `com.android.virt.apex` under `assets/NOTICE.html.gz`.
Both entries match `COPYING` after decoding character references and
removing the HTML wrapper's trailing whitespace.

[NOTICE](NOTICE) groups identical credit lines from 191 of the 221 C files
in the [build rule](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/Android.bp#22).
The other 30 have no copyright header. Following quoted includes through
the local and [arm64 include directories](https://android.googlesource.com/platform/external/strace/+/875391873ca65b09d575a05e860079c5aceb8952/Android.bp#289)
adds 36 headers and two C files. This count includes conditional directives.

The [offline test](../../../../Tests/Android/test_release_microdroid_strace.py)
restores the common terms from `COPYING`. To reproduce its hash, sort the
229 relative paths in byte order. For each path, append the path, a newline
and the original opening comment through the newline after `*/`.
The resulting 376,906 bytes have SHA-256
`d3f6528d141fbe909b14caff49ccb2ebd710b5348e50bd87ab7821160e014274`.

## Build dependencies

The `strace` entry in [module-info.json](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/module-info.json)
lists four shared libraries and two static inputs. The shared libraries
match the `DT_NEEDED` entries in both ELF files. The 737-byte entry at
offsets 70784612 through 70785348 inclusive has SHA-256
`7a4b3ce9c388cb0ad92e221027efcfb18a76dcd15c9502c88dc245bdab792822`.

| Input | Build rules at the manifest revisions |
| --- | --- |
| Shared | Bionic [libc](https://android.googlesource.com/platform/bionic/+/1e1721d77f0129d8c097bc7a745c65cece499ae1/libc/Android.bp#1754), [libdl](https://android.googlesource.com/platform/bionic/+/1e1721d77f0129d8c097bc7a745c65cece499ae1/libdl/Android.bp#62) and [libm](https://android.googlesource.com/platform/bionic/+/1e1721d77f0129d8c097bc7a745c65cece499ae1/libm/Android.bp#493), plus the Clang [libc++](https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+/f2a51799ed27862d57ebe4e6411f4d6b41f89dd7/Android.bp#487) prebuilt |
| Static | Clang [libc++demangle](https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+/f2a51799ed27862d57ebe4e6411f4d6b41f89dd7/Android.bp#528) and [libclang_rt.builtins](https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+/f2a51799ed27862d57ebe4e6411f4d6b41f89dd7/Android.bp#79) prebuilts |

Soong adds the [C++ libraries](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/cc/stl.go#125)
and [system libraries and builtins](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/cc/linker.go#499)
by default. The module list does not show which static archive members
the linker retained. See the [Microdroid runtime credits](../LLVM/NOTICE).
