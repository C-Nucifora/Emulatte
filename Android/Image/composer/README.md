# Build the composer without AOSP

The development image carries a patched display composer. This folder compiles `android.hardware.graphics.composer3-service.ranchu` from pinned AOSP sources on x86-64 Linux. It puts the binary into the stock `com.android.hardware.graphics.composer.ranchu` APEX and signs the result with the AOSP test key the CI build used. It needs no AOSP checkout and no Soong.

[The repacker](../remix/README.md) runs this build and installs the APEX by default, so the images we test in the lab carry it. [The release flow](../release/README.md) runs the same build and signs the APEX again with private keys. The first run on a device began in December 2026. This page covers what the files prove and does not record how that run went. Go through [the device checklist](#what-a-device-still-has-to-show) before relying on an image.

## Run it alone

The repacker is the normal way in. Run the build alone to try a patch without making images. It needs the stock APEX and the OTA tools of CI build 17174557. Both are in the repacker's download cache after one run. These commands unpack them into the current folder, which should be an empty one outside the repository.

```sh
emulatte=/absolute/path/to/Emulatte
cache="$HOME/emulatte-dev/cache"
inputs="$cache/17174557-aosp_cf_arm64_only_phone-userdebug"
unzip -q "$inputs/otatools.zip" -d ota
unzip -q "$inputs/aosp_cf_arm64_only_phone-img-17174557.zip" super.img
ota/bin/simg2img super.img super.raw
ota/bin/lpunpack -p vendor_a super.raw .
ota/bin/fsck.erofs --extract=vendor vendor_a.img
"$emulatte/Android/Image/composer/build.py" "$cache/composer" --otatools ota \
  --stock-apex vendor/apex/com.android.hardware.graphics.composer.ranchu.apex
```

The last two lines of output are the SHA-256 and path of the signed APEX and of the bare service binary. Later runs need only `ota` and `vendor`, so the three image files can go.

| Option | Meaning |
| --- | --- |
| `--patch FILE` | A patch for `device/generic/goldfish`. Repeat it to apply several in order. The default is [goldfish-hwc3.patch](../goldfish-hwc3.patch) |
| `--system-lib64 DIR` | `system/lib64` of the unpacked stock image. The import check then reads the real libraries. Without it the check uses the APEX's libraries and generated stubs |
| `--unpinned` | Accept patches that [inputs.ini](inputs.ini) has no expected result for. Use it to try a patch out |
| `--apex FILE`, `--service FILE` | Copy the signed APEX or the binary here |
| `--jobs N` | Parallel compile and hash jobs. The default is one per core |

You need Python 3.10 or newer, Git, curl, GNU tar, OpenSSL for `avbtool` and a Java runtime for `signapk`. These, `sh` and `cp` come from `PATH` and have no pin. Each result [records them](#the-cache). The repacker brings its own JDK. The toolchains are pinned Linux x86-64 binaries. Run alone, the build does not check the OTA tools you pass. The repacker checks their archive.

### The cache

| Folder | Content | Size |
| --- | --- | ---: |
| `aosp/` | The pinned sources and toolchains | 8.0 GB |
| `base/<key>/` | Generated sources, static libraries, Rust crates and stubs that no patch changes. The key covers the inputs in [inputs.ini](inputs.ini) and every script here | 0.3 GB |
| `patched/<key>/` | The signed APEX, the binary, its unstripped twin, `warnings.txt`, `tools.txt` and a hash list. The key adds the bytes of each patch and whether `--system-lib64` was given | 13 MB |

The first run downloads about 2.7 GB. The cache needs about 10 GB while the two toolchains unpack.

A changed script or pin starts a new `base` folder and a changed patch a new `patched` folder. The tool never deletes one. Remove those you no longer use. A lock file makes a second run on the same cache wait for the first.

Every run that compiles checks the inputs, refuses anything beside them, and compares an existing `base` with the tree ID recorded when its control builds passed. A run that finds its result checks only that result, against its hash list. Those records sit in the same cache, so someone who can write to it could update them too. The check that does not trust the cache comes last. Every run compares the APEX and the binary with [the expected result](#the-expected-result) in the checkout before it copies anything. Only `--unpinned` skips that, and only for patches without one.

`tools.txt` lists the programs taken from `PATH`, with path, SHA-256 and version. It has one list for the run that built the `base` and one for the run that built the result. If a result cannot be reproduced, compare the two files first.

### How long it takes

Measured on the 6-core, 12.9 GB Ubuntu builder.

| Run | Time |
| --- | ---: |
| Empty cache, with downloads | 7 min 8 s |
| Inputs cached, new `base` | 1 min 48 s |
| Changed patch on an existing `base` | 22 s |
| Nothing changed | under 1 s |

The first run spent 5 min 24 s fetching and checking the inputs. Every later run that compiles checks the 47 cached inputs against their hashes again, which took 4 to 14 seconds with SHA-1 tree IDs alone. On another 6-core machine the second hash raised it from 11 to 20 seconds.

## Pinned inputs

[inputs.ini](inputs.ini) names every input. Revisions come from `manifest_17174557.xml`, which Android CI published with the build. They match the [source revisions](../README.md#source-revisions) of tag `android-17.0.0_r2`.

- 25 source projects and 15 crates from `external/rust/android-crates-io`, each as one directory at one commit.
- clang-r596125, Android clang and LLD 22.0.2, toolchain build 15682573. Release configuration cp4a selects it. NDK r27d ships clang 18.
- Rust 1.96.0, Android toolchain build 15669187, with the source of the standard library.
- `aidl`, `hidl-gen` and `create_minidebuginfo` from `prebuilts/build-tools`.
- The stock APEX and its service binary, by SHA-256.

The tool downloads each directory as an archive from android.googlesource.com and recomputes its Git tree ID from the unpacked files. A tree ID covers every file's bytes, name and executable bit, so it pins a directory as a commit pins a project. Git's usual ID is a SHA-1 hash, so [inputs.ini](inputs.ini) also has the ID Git gives the same tree in a SHA-256 repository. The tool computes both from one read. GNU tar unpacks the archive before that check, because the server does not promise the same archive bytes twice. Single files carry a SHA-256. A cached input that fails its check stops the run and stays where it is. Look at it before you delete it.

Two limits in [inputs.py](inputs.py) bound what one run writes before those checks.

| Limit | Value | Pinned inputs |
| --- | ---: | ---: |
| `DOWNLOAD_LIMIT` | 4 GiB | 2.75 GB |
| `UNPACK_LIMIT` | 12 GiB | 8.66 GB |

At a limit the run stops, removes what it was fetching and names the limit. Inputs that already passed stay in the cache. An archive that unpacks to more bytes than it holds, as a sparse file does, stops the run too.

Downloads use at most four connections, the `sync-j` value in the CI manifest. The tool prints that limit when it has something to fetch. If curl fails through a proxy it retries directly over HTTPS.

The repository holds no binaries and no keys. The signing keys are AOSP's public test keys in `hardware/interfaces/apexkey`, which arrive with that project. Anyone can sign with them, so the result is for development only.

To move to another CI build, take the revisions from its manifest and pin the new stock APEX and binary. In a clone of a project, `git rev-parse COMMIT^{tree}` prints the tree ID of the whole project and `git rev-parse COMMIT:DIRECTORY` that of one directory. For the SHA-256 ID, copy the files into a repository made with `git init --object-format=sha256`, then run `git add -A` and `git write-tree`. Rebuild the expected results and raise the limits if the new inputs need it. Check the flag tables in [soong.py](soong.py) against the new `build/soong`. The control build below tells you when they are wrong.

## The expected result

The `[patched]` section of [inputs.ini](inputs.ini) names the APEX and the binary that a list of patches must give. Its key is the SHA-256 of each patch. A changed patch therefore has no expected result, and [a unit test](../../../Tests/Android/test_composer.py) fails until it has one. The build is reproducible, so the hashes hold on any machine.

When you change a patch, a script or an input on purpose:

1. Delete `base` and `patched` in the cache. The new hashes must not come from old results.
2. Run the build. It stops and prints the line for `[patched]`.
3. Replace the old line and name the patches in the comment above it.
4. Run it again. Changing `[patched]` does not start a new `base`, so this takes under a second.

If the build reports another result and you changed nothing, do not update the line. Look at the cache and compare `tools.txt` with that of a good run.

## What each run proves

A new `base` goes through two controls before any patch compiles.

1. The unpatched source must reproduce the stock binary. [elf.py](elf.py) compares the file header, the program headers and every section. It tolerates other bytes only in the build ID and in `.gnu_debugdata`, the compressed symbol names for backtraces. For this build the result is 523,464 bytes of which 16 differ, all in the build ID. The linker computes that ID over the unstripped file, so it also covers debug information the shipped binary no longer has.
2. Repacking the stock binary must reproduce the stock APEX byte for byte.

The patched build then has to pass three checks.

1. Its `DT_NEEDED` list equals the stock one. The APEX manifest lists the libraries the APEX needs and the repack leaves it alone.
2. Every imported symbol exists, with its version, in the libraries the image ships. The resize patch raises the count from 291 to 299. The new ones are `AStatus_isOk@LIBBINDER_NDK`, `drmModeDestroyPropertyBlob`, `systemTime` and five members of `std::__shared_mutex_base`.
3. After signing, the tool extracts the APEX again. Only the service may differ from stock and it must equal the binary just built.

The output does not depend on where the cache is or on the caller's environment. Compilers and generators get only `PATH`, `HOME` and `TMPDIR` from it. Every command runs inside the build tree with relative paths, and the compiler records `/proc/self/cwd` as its directory, as Soong does. Two caches in different folders, one filled by the repacker and one by hand, gave the same APEX bytes.

Soong adds no blanket `-Werror` under `device/`, and neither do the scripts. Warnings from the service's own sources go to `warnings.txt` beside the result. The unpatched source already warns three times about the deprecated `onHotplug` in ComposerClient.cpp. The resize patch adds no warning.

The resize patch does make one class of warning fatal. It changes the module's `-Wthread-safety` to `-Werror=thread-safety` and annotates the DRM client's event lock. The compiler then refuses code that reads the hotplug callback without that lock, and code that lets go of the callback's owner while holding it. The second rule guards against a deadlock. `Composer::createClient` holds the service's client lock while the new client registers with the DRM client, which takes the event lock. `~ComposerClient` takes the client lock. A client that ended inside the event lock would wait for a starting client that waits for it. Stock has neither the event lock nor a reference that can end there.

## Where a plain NDK build goes wrong

Each of these showed up as a difference from the stock binary. The scripts handle all five.

1. Generated AIDL headers. The `aidl` in SDK Build Tools 37.0.0 emits `static inline const std::string hash`. The one in `prebuilts/build-tools` at the manifest revision emits a hidden `constexpr std::string_view`. Use the pinned generator, and the pinned `hidl-gen` beside it.
2. An unfrozen interface. composer3 V6 is not frozen, and release configuration cp4a sets `RELEASE_AIDL_USE_UNFROZEN` to false. Soong then generates V6 to act as V5. It passes `--previous_api_dir` for version 5 and `--previous_hash 07c2ff93a65553c0f274ab0f688fd55f42402fac`. Without them `aidl` writes headers for V6, while the APEX declares version 5.
3. Rust inside a C++ binary. The service links gfxstream's `libvirtgpu_kumquat_ffi` statically, with 15 crates and Rust's standard library. The NDK has no Rust toolchain. The 154 Rust symbols match stock only when each crate gets Soong's `-C metadata` values, the module name and then `rlib-std` for crates outside the toolchain. The standard library has to be compiled from the toolchain's own source with `--sysroot=/dev/null`.
4. LLNDK stubs. Soong links vendor code against stub libraries that `ndkstubgen` writes from each `map.txt` file, not against the device's libraries. The real `libsync.so` has no version definitions, so a link against it loses the `LIBSYNC` version on every import.
5. Link order and object kinds. Soong puts each static library before the ones it depends on, links complete archives and builds bionic's `crtbegin` and `crtend` outside LTO. `mesa_util` has 91 objects. Leaving out the unused ones moved `fcntl`, `realloc` and `syscall` in `.dynsym` and the PLT. An LTO `crtbegin` reordered the GOT.

Two smaller rules matter as well. Soong takes a module's defaults first, then its own properties, then the `target.android` blocks of both. That order decides the order of the `DT_NEEDED` entries. Soong also quotes flags for the shell, so `-DX="y"` keeps its quotes and `"-Xclang -target-feature"` becomes two arguments.

## How the APEX is repacked

[apex.py](apex.py) uses the tools in `otatools.zip`. Given the stock binary it reproduces the stock APEX byte for byte, so the keys and flags are the ones the CI build used.

1. `deapexer extract` unpacks the stock payload. The script replaces `bin/hw/android.hardware.graphics.composer3-service.ranchu` and nothing else.
2. `apexer --force --payload_only` builds `apex_payload.img` from the stock `apex_manifest.pb` and `apex_build_info.pb`. The build info supplies the file contexts, owners, modes and the ext4 format. The key is `com.android.hardware.pem`. With `--do_not_check_keyname` the vbmeta would record another key name.
3. `avbtool verify_image` checks the new image against that key.
4. The script copies the stock container and swaps the stored `apex_payload.img` entry. The other six entries keep their bytes, order, dates and compression.
5. `signapk --disable-v1 --align-file-size` signs the container with `com.android.hardware.x509.pem` and `com.android.hardware.pk8`.

The patched APEX is 4,096 bytes larger than stock. The repacker installs it under the stock file name, then rebuilds the vendor image, its hashtree, the root vbmeta and super.

## What apexd checks

Read from apexd at `system/apex` 2e7861ee, the revision in the CI manifest. It describes the source, not a run with this APEX.

- apexd reads `apex_payload.img`, `apex_manifest.pb` and `apex_pubkey` from the container, in `ApexFile::Open` at `apexd/apex_file.cpp:134`.
- It verifies the payload's vbmeta signature against the `apex_pubkey` inside the same file, at `apexd/apexd.cpp:563`. It consults no other key on the partition. On a mismatch it reports `Failed to verify Apex Verity data` and the activation fails.
- An update in `/data` must carry the same `apex_pubkey` as the pre-installed APEX, at `apexd/apexd.cpp:1185`. In a development image that is the public test key, so this check stops nobody.
- It mounts a pre-installed APEX without dm-verity, at `apexd/apexd.cpp:527`. The vendor partition's own hashtree covers the file, which is why the repacker rebuilds that hashtree and the vbmeta.
- The ranchu and drm_hwcomposer APEXes share the module name `com.android.hardware.graphics.composer`. If their public keys differ apexd installs neither and logs `Multi-install APEXes for com.android.hardware.graphics.composer have different public keys.`, at `apexd/apex_file_repository.cpp:96`. Signing with another key means signing both again.
- apexd picks one of the two by file name through `ro.boot.vendor.apex.com.android.hardware.graphics.composer`, at `apexd/apex_file_repository.cpp:81`. The replacement keeps the stock file name for that reason.

## Which composer an image carries

`ro.emulatte.composer_sha256` is the SHA-256 of the composer APEX, or `stock` if the image keeps Google's. The repacker writes it to `build.prop`. In a source build [Android.bp](Android.bp) hashes the APEX it installs and an init script sets the property. A pinned value leads from the property to the patches in [inputs.ini](inputs.ini).

Release signing changes an APEX after the build. The property keeps the hash of the file before that, so it still matches the pin and not the file in the image.

## What a device still has to show

Everything above is a statement about files. Check these points on a booted guest, for each image you rely on.

- `ro.emulatte.composer_sha256` has the value you expect.
- apexd activates the APEX and init starts `vendor.hwcomposer-3` in the `hal_graphics_composer_default` domain.
- The service registers `android.hardware.graphics.composer3.IComposer/default` and SurfaceFlinger composes through it.
- The patch works. A resize keeps the display attached, a failed resize keeps the old mode and hotplug callbacks do not race.
- The composer survives SurfaceFlinger dying during a resize. Open several app windows, resize one without pause and kill SurfaceFlinger. Android must come back each time. A stuck composer shows one thread inside `ComposerClient::~ComposerClient` below `DrmClient::handleHotplug` and another inside `DrmClient::registerOnHotplugCallback` below `Composer::createClient`.
- [External displays](../README.md#install-the-product-and-both-patches) stay off until someone sets `ro.vendor.emulatte.external_displays`. The stock SELinux policy lets the composer read it. Check that it does.
