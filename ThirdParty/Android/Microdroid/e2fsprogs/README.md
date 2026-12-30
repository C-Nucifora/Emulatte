# e2fsprogs in Microdroid

The [manifest for Android CI build 17174557][manifest] pins
[platform/external/e2fsprogs at 41ffd36afa6e3b01805bb0af457adbdddfd3a4ac][source].
[Microdroid's system image rule][image] selects three tools. Their Android
`shared_libs` lists name seven libraries from this project.

| Module | C files | Source list |
| --- | ---: | --- |
| `e2fsck.microdroid` | 28 | [e2fsck/Android.bp][check] |
| `mke2fs.microdroid` | 4 | [misc/Android.bp][make] |
| `resize2fs.microdroid` | 6 | [resize/Android.bp][resize] |
| `libext2fs` | 84 | [lib/ext2fs/Android.bp][ext2fs] |
| `libext2_blkid` | 12 | [lib/blkid/Android.bp][blkid] |
| `libext2_com_err` | 5 | [lib/et/Android.bp][et] |
| `libext2_e2p` | 25 | [lib/e2p/Android.bp][e2p] |
| `libext2_uuid` | 10 | [lib/uuid/Android.bp][uuid] |
| `libext2_quota` | 11 | [lib/support/Android.bp][quota] |
| `libext2_misc` | 2 | [misc/Android.bp][misc] |

[e2fsck][check-libs], [mke2fs][make-libs] and [resize2fs][resize-libs]
list `libext2fs`, `libext2_blkid`, `libext2_com_err`, `libext2_e2p` and
`libext2_uuid`. The first two also list `libext2_quota`. Only `mke2fs`
lists `libext2_misc`. The [mke2fs defaults][make] select `libc++_static`.

Within e2fsprogs, `libext2fs` lists `libext2_com_err` and, on Android,
`libext2_uuid`. The blkid library also lists UUID. Both `libext2_quota`
and `libext2_misc` list `libext2fs` and `libext2_com_err`. Quota also
lists blkid, and misc lists quota.

The [image inventory][inventory] reports that all three tools load
`libext2fs.so`, `libext2_e2p.so` and `libext2_blkid.so`. The table traces
source inputs. Check the final ELF dependencies and linker maps to
identify the libraries and objects in a particular build.

## Quota and static inputs

The [quota rule][quota] compiles `devname.c`, `dict.c`, `mkquota.c`,
`parse_qtype.c`, `plausible.c`, `profile.c`, `profile_helpers.c`,
`prof_err.c`, `quotaio.c`, `quotaio_tree.c` and `quotaio_v2.c` together.
The separate `libext2_profile` rule also compiles `profile.c` and
`prof_err.c`. None of the three tools lists that library.

[The static and ramdisk e2fsck rules][static-check] and
[mke2fs.ota_recovery][static-make] put the lists containing quota in
`static_libs`. The Microdroid variants use `shared_libs`. Separately,
[Microdroid first-stage init][init] inherits [a static UUID input][defaults],
and [libfs_mgr.microdroid][fs-mgr] lists UUID in `whole_static_libs`.

## Original texts and credits

[NOTICE](NOTICE) reproduces the [project notice][notice], including
the GNU GPL v2 and GNU Library GPL v2 texts. [lib/uuid/COPYING](lib/uuid/COPYING)
reproduces the [UUID terms][copying]. The UUID source headers supply the
copyright lines absent from that file.

[CREDITS](CREDITS) preserves 226 excerpts from 176 C files and 44 headers.
[lib/et/com_right.NOTICE](lib/et/com_right.NOTICE) preserves [lines 1 to 39
of com_right.c][kth] separately. The original byte for the ö in Kungliga
Tekniska Högskolan is `0xf6` in that file. Read it as ISO-8859-1.

[ERROR-TABLES](ERROR-TABLES) includes the permission notice and author
credit in the [documentation][manual] referenced by [com_err.h][com-err].
It also preserves the header of [ext2_err.et.in][template]. Android lists
the generated C files directly. The pinned `lib/et/et_c.awk` and
`et_h.awk` scripts reproduced `prof_err.c` and `prof_err.h` byte for byte
from [prof_err.et][profile]. They also reproduced `ext2_err.c` and
`ext2_err.h` after substituting the version string from the checked-in
C file, `android-platform-15.0.0_r5-314-ga1f793f6b`, for
`@E2FSPROGS_VERSION@` in the template.

The project summary and individual files use different wording.

- The 12 blkid C files name the GNU Lesser GPL without a version.
  Both misc library sources name GNU Library GPL version 2.
- The error library includes MIT Student Information Processing Board
  notices and the separate Stockholm notice. The quota dictionary carries
  Kaz Kylheku's terms and modification statement. The MIT Kerberos notice
  in `profile.c` and `profile.h` continues past `%End-Header%`.
- The ext2fs sources include GPL wording in the CRC, red-black tree and
  UTF-8 code. `dirhash.c` credits Jeremy Fitzhardinge below the opening
  comment. `sha256.c` and `sha512.c` mention GPLv2 and GNU Library GPL v2
  in the same header.

## Reproduce the excerpts

Start with the 187 C paths in the table's `srcs` lists. Use the Android
branch of the rules, including `unix_io.c` and `test_io.c`. Follow local
includes through the source directories and [exported headers][headers].
The includes reference 65 local headers. We excluded two of them.
Only the [DEBUG_PROGRAM block][debug] includes `argv_parse.h`.
[config.h][config] defines `HAVE_INTTYPES_H`, so [uuidP.h][uuid-private]
uses `inttypes.h` instead of `uuid_types.h`. The review covers the other
63 headers. Compiler dependency files would establish which headers a
particular build used.

For each `path:first-last` in CREDITS, take those one-based lines from
the pinned file, including the final line feed. Keep the label on its
own line and a blank line between entries. The excerpts alone in file
order total 94,689 bytes. Their concatenated SHA-256 is
`2d6728016d350cd6db85064b4f72f0fa6c1ee981af0c89fdd36b2ff119d37dd7`.
We found no separate credit in the other ten C files or 19 headers.
The [offline tests][tests] also check both upstream texts, the error table
credits and the raw Stockholm header.

[manifest]: https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/manifest_17174557.xml
[source]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/
[image]: https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/microdroid/Android.bp#86
[check]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/e2fsck/Android.bp#20
[make]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/misc/Android.bp#59
[resize]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/resize/Android.bp#23
[ext2fs]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/ext2fs/Android.bp#26
[blkid]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/blkid/Android.bp#24
[et]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/et/Android.bp#24
[e2p]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/e2p/Android.bp#22
[uuid]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/uuid/Android.bp#30
[quota]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/support/Android.bp#22
[misc]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/misc/Android.bp#30
[check-libs]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/e2fsck/Android.bp#52
[make-libs]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/misc/Android.bp#45
[resize-libs]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/resize/Android.bp#12
[inventory]: ../../../../Docs/Licences.md#microdroid-programs-and-libraries
[static-check]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/e2fsck/Android.bp#86
[static-make]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/misc/Android.bp#125
[init]: https://android.googlesource.com/platform/system/core/+/f27a8b52f9bf2b6c185c244ea0d7373df6ecfd8a/init/Android.bp#610
[defaults]: https://android.googlesource.com/platform/system/core/+/f27a8b52f9bf2b6c185c244ea0d7373df6ecfd8a/init/Android.bp#508
[fs-mgr]: https://android.googlesource.com/platform/system/fs/fs_mgr/+/82b935c429852ae74506089ce83c32ccaa2ad57f/Android.bp#177
[notice]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/NOTICE
[copying]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/uuid/COPYING
[kth]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/et/com_right.c#1
[manual]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/et/com_err.texinfo#36
[com-err]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/et/com_err.h#7
[template]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/ext2fs/ext2_err.et.in#1
[profile]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/support/prof_err.et
[uuid-private]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/uuid/uuidP.h#35
[headers]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/Android.bp#24
[debug]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/support/profile.c#1741
[config]: https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/config.h#15
[tests]: ../../../../Tests/Android/test_microdroid_e2fsprogs.py
