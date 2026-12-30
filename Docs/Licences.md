This is an engineering inventory, not legal advice.

# Licences and source obligations

This lists what Emulatte distributes or will distribute, and what each licence asks of the distributor. Nothing has been released yet.

The original checks on 24 and 25 December 2026 used `main` at `8abe298` and Android CI build 17174557. On 28 December we checked the signed test image and its dependencies. Build 17174557 and tag `android-17.0.0_r2` share build ID `CP4A.261205.010`. Use the [CI manifest](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/manifest_17174557.xml) for the exact project revisions.

## How to read the tables

The last column uses these words.

| Word | What the distributor does |
| --- | --- |
| Notice | Keep the copyright notices with the binary. |
| Text | Include the full licence text. |
| Mark | Say which files changed. |
| Source | Provide the complete corresponding source, or a written offer for it. |
| Relink | Let the recipient run the program with a changed copy of the library. |

The rules behind those words are as follows.

- **Apache-2.0**, section 4, asks for Text, Mark on changed files and the relevant parts of any upstream `NOTICE` file.
- **BSD and MIT** licences ask for Notice and Text in the documentation or other material shipped with the binary.
- **0BSD** asks for nothing.
- **GPL-2.0**, section 3, asks for the source with the binary, or a written offer to any third party that stays valid for at least three years. Offering equivalent access to source from the same place as the binary also counts. Source includes the scripts that control compilation and installation. Section 3(c) permits passing on offer information only for noncommercial distribution when the distributor received the binary with such an offer.
- **LGPL-2.1**, section 4, asks for the library's source. Section 6 covers a program that links the library. It asks for a prominent notice, the licence text and Relink, for example through a shared library.
- **LGPL-3.0**, [section 4](https://android.googlesource.com/platform/external/elfutils/+/908287ff6897e618f7a484126d06c61ab49e2126/COPYING-LGPLV3#79), covers combined works. Include both the GPL and LGPL texts. Tell recipients which library the program uses. Preserve their ability to modify the library and debug those changes. Check the relinking options and any installation information required under [GPL-3.0 section 6](https://android.googlesource.com/platform/external/elfutils/+/908287ff6897e618f7a484126d06c61ab49e2126/COPYING#245).

## What ships where

| Artefact | Holds | Distributed |
| --- | --- | --- |
| Release app and disk image, from [package.sh](../Tools/Release/package.sh) and [dmg.sh](../Tools/Release/dmg.sh) | Mac app, engine, renderer, licence texts | Planned |
| Android image package, from [image-package.py](../Tools/Release/image-package.py) | Nine disk images | Planned |
| Development app from [build-macos.sh](../Tools/build-macos.sh) | Mac app only | Not as a binary |
| [Repacked development image](../Android/Image/remix/README.md) | Stock build with our changes and public test keys | Never |
| [microG variant](../Android/Image/microg/README.md) of the image | The image with two microG apps and a framework change | Not decided |

## Mac app

`Package.swift` declares no external package. The app links libraries and frameworks that come with macOS and ships none of them.

| Component | Upstream | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| Mac app (`macOS`, `Runtime`, `Shared`) | This repository | Release commit | Apache-2.0, [LICENSE](../LICENSE) | Our own code | Text, Notice |
| Package inspector, six files in `Shared/APKInspector` | [Avo AvoPackages](../ThirdParty/AvoPackages/README.md) | `9e1f1ba18ef8` | Apache-2.0 | Adapted. Each file says so. | Text, Notice, Mark, Avo's `NOTICE` |
| Sparkle. Planned, not yet a dependency. | [sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle/blob/2.11.1/LICENSE) | 2.11.1 | MIT. Its licence file also covers bsdiff and SUSignatureVerifier (two-clause BSD terms), sais-lite (MIT terms) and Ed25519 (zlib-style terms). | None | Text, Notice for each |

## Engine

[build-avo-vmm.sh](../Tools/Engine/build-avo-vmm.sh) collects the licence texts into `build/Engine/licenses`. `package.sh` copies them into the app. During packaging and verification, [check-licenses.py](../Tools/Release/check-licenses.py) checks for the texts listed in the index and compares all four Avo files with [the repository copies](../ThirdParty/AvoEngine). Rebuild the engine after changing its patches or notices.

| Component | Upstream | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| `avo-vmm`, crates `avo-vmm`, `hvf` and `hvf-sys` | [nizwar/avo](https://github.com/nizwar/avo), `engine/hvf` | `8758854f168b`, hash in [avo-source.sh](../Tools/Engine/avo-source.sh) | BSD-3-Clause, as Avo's `NOTICE` and `Cargo.toml` declare. See the [attribution note](../ThirdParty/AvoEngine/README.md). | [Engine patches](../Tools/Engine/patches) under Apache-2.0 | Notice, BSD text, Apache text |
| Vulkan layer inside the engine, C layer | Avo, `engine/hvf/vmm/layer` | Same | BSD-3-Clause, with the engine crates | `native_astc.c` reports long runs of pipeline compilation. | Notice, Text |
| Vulkan layer inside the engine, `frag_outputs.c` and `.h` | Avo, `guest/gfxsync/src` | Same | Apache-2.0. We apply Avo's root licence, since the files have no header. | None | Text, Notice |
| smoltcp | [smoltcp-rs/smoltcp](https://github.com/smoltcp-rs/smoltcp) | 0.14.0 | 0BSD | None. The offline build edits its manifest. | Nothing |
| managed | [smoltcp-rs/rust-managed](https://github.com/smoltcp-rs/rust-managed) | 0.8.0 | 0BSD | None | Nothing |
| mio | [tokio-rs/mio](https://github.com/tokio-rs/mio) | 1.2.5 | MIT | None | Notice, Text |
| libc | [rust-lang/libc](https://github.com/rust-lang/libc) | 0.2.191 | MIT or Apache-2.0 | None | Notice, Text |
| bitflags | [bitflags/bitflags](https://github.com/bitflags/bitflags) | 1.3.2 | MIT or Apache-2.0 | None | Notice, Text |
| byteorder | [BurntSushi/byteorder](https://github.com/BurntSushi/byteorder) | 1.5.0 | Unlicense or MIT | None | Notice, Text under MIT |
| cfg-if | [rust-lang/cfg-if](https://github.com/rust-lang/cfg-if) | 1.0.5 | MIT or Apache-2.0 | None | Notice, Text |
| heapless | [rust-embedded/heapless](https://github.com/rust-embedded/heapless) | 0.9.3 | MIT or Apache-2.0 | None | Notice, Text |
| hash32 | [japaric/hash32](https://github.com/japaric/hash32) | 0.3.1 | MIT or Apache-2.0 | None | Notice, Text |
| stable_deref_trait | [storyyeller/stable_deref_trait](https://github.com/storyyeller/stable_deref_trait) | 1.2.1 | MIT or Apache-2.0 | None | Notice, Text |
| log | [rust-lang/log](https://github.com/rust-lang/log) | 0.4.34 | MIT or Apache-2.0 | None | Notice, Text |
| Rust standard library and its dependencies | [rust-lang/rust](https://github.com/rust-lang/rust/blob/main/COPYRIGHT) | **Not pinned.** Whatever stable toolchain builds. | Mostly Apache-2.0 or MIT. Some files differ. | None | Notice, Text for what the build collects |

The pinned Avo archive supplies `Cargo.lock`. Both engine builds use the 11 third-party crates listed here. We checked the versions against `cargo tree --frozen -p avo-vmm -e normal,build --target aarch64-apple-darwin` and each build's `INDEX.txt`. The `--offline` build takes six of these crates from GitHub commits in [avo-vmm-crates.txt](../Tools/Engine/avo-vmm-crates.txt).

## GPU renderer

[build-renderer.sh](../Tools/Engine/build-renderer.sh) writes the licence texts into `build/Renderer/licenses`. The build and release checks compare each upstream text, the cJSON notice and `source-notices.txt` with [the recorded hashes](../Tools/Engine/renderer-licenses.sha256) for [these source pins](../Tools/Engine/renderer.sources). The release checks also compare the ANGLE files with the copies in this repository and the copyright list with the hash in the build's index.

The patches mark changes in 16 upstream gfxstream files and 10 MoltenVK files. The build also marks the MoltenVK script it edits to record the pinned revision. The first gfxstream patch matches Avo’s ASTC fix. A later patch credits that fix in the same source file.

The three libraries built here are the gfxstream backend, Vulkan loader and MoltenVK. [package.sh](../Tools/Release/package.sh) extracts a fourth, the Vulkan layer, from the engine. Its sources are in the [engine table](#engine). The inventory also keeps licences for other platforms and tests. For example, gfxstream links stb into [test support](https://github.com/google/gfxstream/blob/ec3143b4ac345af198b3f5690bfc79c728128704/host/testlibs/support/CMakeLists.txt#L15-L46).

| Component | Upstream | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| gfxstream | [google/gfxstream](https://github.com/google/gfxstream) | `ec3143b4ac34` | Apache-2.0 | Eight [patches](../Tools/Engine/renderer-patches), including Avo's ASTC fix and optional parallel pipeline compilation. | Text, Notice, Mark |
| ANGLE shader in gfxstream | [EtcToBc.comp](https://github.com/google/angle/blob/836cc5e2ce6926325f87bf609654f78ebfb8dcf4/src/libANGLE/renderer/vulkan/shaders/src/EtcToBc.comp) | `836cc5e2ce69` | [BSD-3-Clause](../ThirdParty/ANGLE/LICENSE) | gfxstream adapted it. We make no further changes. | [Notice](../ThirdParty/ANGLE/NOTICE), Text |
| Avo's ASTC fix, renderer patch 0001 | [nizwar/avo](https://github.com/nizwar/avo) | `8758854f168b` | Apache-2.0 | None | Text, Notice, Avo's `NOTICE` |
| GLM, inside gfxstream | gfxstream `third_party/glm` | Same as gfxstream | Happy Bunny or MIT | None | Notice, Text |
| libdrm headers, inside gfxstream | `third_party/drm` | Same | MIT | None | Notice, Text |
| OpenGL headers, inside gfxstream | `third_party/opengl` | Same | Khronos MIT-style, Apache-2.0 and SGI terms | None | Notice, Text |
| RenderDoc header, inside gfxstream | `third_party/renderdoc` | Same | MIT | None | Notice, Text |
| stb, gfxstream test support | `third_party/stb` | Same | MIT or public domain | None | Notice, Text under MIT |
| Vulkan headers, inside gfxstream | `third_party/vulkan` | Same | Apache-2.0 | None | Text, Notice |
| X11 and XCB headers, inside gfxstream | `third_party/x11`, `third_party/xcb` | Same | MIT-style | None | Notice, Text |
| Vulkan-Headers, for the loader | [KhronosGroup/Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers) | `c46850864f46` | Apache-2.0 or MIT | None | Notice, Text |
| Vulkan-Loader | [KhronosGroup/Vulkan-Loader](https://github.com/KhronosGroup/Vulkan-Loader) | `f866657ff687`, 1.4.365 | Apache-2.0 | None | Text, Notice |
| cJSON, inside the loader | `loader/cJSON.c` | Same as loader | MIT | None | Notice, Text |
| Loader JSON helpers | [`loader/loader_json.c`](https://github.com/KhronosGroup/Vulkan-Loader/blob/f866657ff687a36d767cd7783bab800e31ebafaa/loader/loader_json.c#L1-L23) and `loader_json.h` | Same as loader | MIT | None | Notice, Text |
| MoltenVK | [KhronosGroup/MoltenVK](https://github.com/KhronosGroup/MoltenVK) | `458870543b9b`, 1.4.0 | Apache-2.0. See the Wine note below. | Two [patches](../Tools/Engine/moltenvk-patches) exclude the DXTn fallback on Apple silicon and synchronise access to shader variants and pipeline caches. | Text, Notice, Mark |
| cereal | [USCiLab/cereal](https://github.com/USCiLab/cereal) | `51cbda5f30e5` | BSD-3-Clause | None | Notice, Text |
| SPIRV-Cross | [KhronosGroup/SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross) | `0a88b2d5c087` | Apache-2.0 or MIT for the converter sources. MIT for `GLSL.std.450.h` and `spirv.hpp`. | None | Text, Notice |
| SPIRV-Tools | [KhronosGroup/SPIRV-Tools](https://github.com/KhronosGroup/SPIRV-Tools) | `783d7033613c` | Apache-2.0 | None | Text, Notice |
| SPIRV-Headers | [KhronosGroup/SPIRV-Headers](https://github.com/KhronosGroup/SPIRV-Headers) | `bab63ff679c4` | Khronos MIT-style | None | Notice, Text |
| Vulkan-Headers, for MoltenVK | [KhronosGroup/Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers) | `088a00d81d1f` | Apache-2.0 or MIT | None | Notice, Text |

`source-notices.txt` includes the full headers of the [arm64 loader assembly](https://github.com/KhronosGroup/Vulkan-Loader/blob/f866657ff687a36d767cd7783bab800e31ebafaa/loader/unknown_ext_chain_gas_aarch.S#L1-L20) and the [SPIRV-Tools disassembler](https://github.com/KhronosGroup/SPIRV-Tools/blob/783d7033613cedaa7147d0700b517abc5c32312d/source/disassemble.cpp#L1-L15). The loader uses the assembly when its assembler check passes. The [SGI licence](https://github.com/google/gfxstream/blob/ec3143b4ac345af198b3f5690bfc79c728128704/third_party/opengl/LICENSE#L23-L38) leaves a placeholder for dates of first publication. The OpenGL ES headers give revision dates only.

**Wine note.** MoltenVK's `MoltenVK/MoltenVK/Utility/MVKCodec.mm` carries an Apache-2.0 header with a CodeWeavers copyright. A comment credits Connor McAdams' DXTn decoder in [Wine](https://github.com/wine-mirror/wine/blob/master/LICENSE), which uses LGPL-2.1 or later. Permission to relicense the decoder remains unconfirmed.

Our arm64 macOS 15 and later build excludes the CPU decoder and both Metal decompression kernels. The build checks the library's symbols and embedded shaders for traces of the fallback. The source notices retain the Wine credit. Recheck the exclusion when changing the MoltenVK revision or deployment target.

gfxstream [imported ANGLE's shader](https://github.com/google/gfxstream/commit/6ce6ee88e3646338bca01821e60e66366e0b333d) and adapted it into [astc_to_bc3.comp](https://github.com/google/gfxstream/blob/ec3143b4ac345af198b3f5690bfc79c728128704/host/vulkan/emulated_textures/shaders/astc_to_bc3.comp#L15-L19). The renderer builds with [three compiled variants](https://github.com/google/gfxstream/blob/ec3143b4ac345af198b3f5690bfc79c728128704/host/vulkan/emulated_textures/shaders/decompression_shaders.h#L27-L35). The renderer's `angle/` folder holds the shader's 2019 copyright and ANGLE's [2018 licence](https://github.com/google/angle/blob/836cc5e2ce6926325f87bf609654f78ebfb8dcf4/LICENSE). The 2015 notice in `gfxstream/third_party/qnx/` stays separate.

## Android image

The image is Google's CI build with our additions. The development repack and the [release re-signing](../Android/Image/release/README.md) both keep Google's kernel and most of its userspace. No full source build has been made, so this section does not cover one.

On 28 December 2026 we checked a private image built from CI 17174557 at `fa08fc3e` and signed with test keys. The [notice scan](../Android/Image/release/README.md#check-notice-coverage) at `79d21651` looked up regular files in `bin`, `lib`, `lib64`, `app` and `priv-app` in each partition's `etc/NOTICE.xml.gz`.

| Partition | Files checked | Missing an exact path |
| --- | ---: | ---: |
| `system` | 1,121 | 44 |
| `system_ext` | 23 | 3 |
| `product` | 27 | 1 |
| `vendor` | 126 | 0 |
| Total | 1,297 | 48 |

Of those 48 files, 45 came from Android. We traced each to a project in the build's module list. Forty-four matched the input byte for byte. The release tool re-signed `webview.apk`. Emulatte added `EmulatteGuestService.apk`, `libplayerguest_jni.so` and `EmulatteLogReader.apk` in `system_ext`.

Only the `system_ext` index parsed as strict XML. The reader had to replace invalid characters in copies of the other three partitions' licence texts. Every referenced content ID had a non-empty text.

A missing path can still have credits elsewhere. A listed path can also have an incomplete or incorrect entry.

- The partition indexes omit the kernel, its modules and Emulatte's additions.
- The virtualisation module gives the second kernel and U-Boot the Apache 2.0 entry. That is wrong for both.
- The 91 compressed APEX notices in `assets/NOTICE.html.gz` matched the originals byte for byte. They list licence texts without mapping each one to a file.

| Component | Upstream | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| **GPL** Linux kernel in `boot.img` | `kernel/common` | `6.18.32-android17-5-g7db742ad9d16-ab16041044-4k` | GPL-2.0 with the Linux syscall note | None | Source, Text, Notice |
| **GPL** 161 kernel modules in 169 locations | `kernel/common` and two module projects, below | Same build | GPL. Module tags are below. | None | Source, Text, Notice |
| **GPL** Second kernel, in `com.android.virt` | `kernel/common` | `6.12.77-android16-6-g6302a0abb9ea-ab15373265` | GPL-2.0 with the Linux syscall note | None | Source, Text, Notice |
| **GPL** Crash dump kernel, in the Microdroid image | `kernel/common` | `6.12.63-android16-6-g9d9c7472ef9e-ab14882719` | GPL-2.0 with the Linux syscall note | None | Source, Text, Notice |
| **GPL** U-Boot, in `com.android.virt` | `external/u-boot` | `2025.01-g9d63f7b17f69-ab16106771` | GPL-2.0 | None | Source, Text, Notice |
| **GPL** and **LGPL** userspace | AOSP projects, below | `manifest_17174557.xml` | Below | The release tool drops debug files. | Source, Text, Notice, Relink |
| Other AOSP userspace | [android.googlesource.com](https://android.googlesource.com/platform/manifest) | `manifest_17174557.xml` | Mostly Apache-2.0, with many others in the notice files | Properties, configuration, SELinux policy, removed files. Re-signed for release. | Text, Notice, Mark |
| Guest service | This repository, `Android/GuestService` | Commit in `ro.emulatte.revision` | Apache-2.0 for our code. See the native library below. | Added | Text, Notice |
| Overlays, configuration and SELinux rules | This repository, `Android/Image`. The audio policy file is AOSP's. | Same | Apache-2.0 | Added. The audio policy file is marked as changed. | Text, Notice, Mark |
| Display composer service | `device/generic/goldfish` | `6d6774dfaa9a` | Apache-2.0 | [goldfish-hwc3.patch](../Android/Image/goldfish-hwc3.patch). The external display patch is off by default. | Text, Notice, Mark |
| Code linked into our composer build | Source trees and Rust crates, [below](#code-in-the-patched-composer) | Below | Permissive. See below. | Only goldfish is patched. | Text, Notice |

The guest service's JNI library matched the default build. It loads `libc` and `libdl`. The linker map shows 96 bytes of startup code from `crtbegin_so` and no members from either compiler archive. Include the startup code when checking the NDK notices.

### Code in the patched composer

The [goldfish patch](../Android/Image/goldfish-hwc3.patch) marks each of the 22 files it changes. The optional [external display patch](../Android/Image/goldfish-external-display.patch) reuses the notice in `Display.cpp`.

We used debug line tables to identify the sources in [build 17174557](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1) and our [pinned build](../Android/Image/composer/inputs.ini). Entries with a source line number cover 303,292 of 307,864 bytes of `.text` in the stock service and 273,116 of 313,656 bytes in our build. The stripped and unstripped copies of our service have identical `.text` sections. The table can miss code without line numbers.

The [repacker](../Android/Image/composer/apex.py) keeps the original `assets/NOTICE.html.gz` in the APEX. Both copies have SHA-256 `64d1123e7de44169ae2a92581abc4eff0b31f53b4ece7a2c98d1f09e68931a2e`. Its 52 texts include the project licences for Mesa and libyuv. They omit individual Mesa credits, [Intel’s notice for the generated Vulkan table](https://android.googlesource.com/platform/external/mesa3d/+/3881e3b53fbc3c8ffe3cc2e595f89014a8dca17d/src/vulkan/util/vk_dispatch_table_gen.py#1) and six libyuv credits dated after 2011.

The [composer supplement](../ThirdParty/Android/Composer/NOTICE) preserves the original notices for 37 Mesa files, the generated table and those six libyuv files. It also covers four libdrm headers and two more Mesa headers. We checked the preprocessed sources against the rebuilt service. For example, the DRM headers supply the atomic commit flag and pixel format, and Mesa's `MAX2` macro advances the debug options parser. The [offline export](../Android/Image/release/README.md#collect-supplemental-notices) also includes the [LLVM exception](../ThirdParty/Android/Terminal/LLVM/NOTICE) and [Rust library credits](../ThirdParty/Android/Terminal/Rust/COPYRIGHT-library.html).

| Tree | Pin | Licence file | Licence | Distributor must |
| --- | --- | --- | --- | --- |
| `device/generic/goldfish` | `6d6774dfaa9a` | None for `hals/hwc3`. File headers. | Apache-2.0. `EdidInfo.cpp` has no header. | Text, Notice, Mark |
| `external/mesa3d` | `3881e3b53fbc` | `LICENSE` | MIT in the 37 files and two additional headers | Notice, Text |
| `external/libdrm` | `ee004b62132e` | `drm.h`, `drm_mode.h`, `drm_fourcc.h`, `xf86drmMode.h` | MIT | Notice, Text |
| `external/libyuv` | `bfa87b7dff1c` | `LICENSE`, `PATENTS` | BSD-3-Clause | Notice, Text |
| `external/jsoncpp` | `97cca484243e` | `LICENSE` | Public domain or MIT | Notice, Text under MIT |
| `bionic` | `1e1721d77f01` | `libc/NOTICE` | BSD in all 7 contributing files | Notice, Text |
| `frameworks/native` | `593e3052380a` | `NOTICE` | Apache-2.0 | Text, Notice |
| `hardware/interfaces` | `ad6c3f901a7d` | `NOTICE` | Apache-2.0 | Text, Notice |
| `hardware/google/gfxstream` | `84e9068946c8` | `LICENSE` | Apache-2.0 | Text, Notice |
| `system/core` | `f27a8b52f9bf` | `libutils/NOTICE`, `libcutils/NOTICE` | Apache-2.0, from file headers | Text, Notice |
| `system/libbase` | `fb6ac5c11eca` | `NOTICE` | Apache-2.0 | Text, Notice |
| clang-r596125, for libc++ and the compiler runtime | `f2a51799ed27` | `NOTICE` | Apache-2.0 with LLVM exception, from file headers | Text, Notice |
| Rust 1.96.0 standard library | `b574c3c3c7bb` | `share/doc/rustc/COPYRIGHT-library.html` | Apache-2.0 or MIT. Android also lists NCSA and BSD-2-Clause. | Notice, Text |
| Crates `errno`, `libc`, `log` and `thiserror` | `c364c9c79ebd` | `LICENSE` in each | MIT or Apache-2.0 | Notice, Text |
| Crate `rustix` | `c364c9c79ebd` | `LICENSE` | Apache-2.0 with LLVM exception, Apache-2.0 or MIT | Notice, Text |
| Crate `zerocopy` | `c364c9c79ebd` | `LICENSE`, `LICENSE-BSD` | BSD-2-Clause, Apache-2.0 or MIT | Notice, Text |
| Crates `bitflags` and `cfg-if` | `c364c9c79ebd` | `LICENSE` in each | MIT or Apache-2.0. Linked, with no instruction traced. | Notice, Text |

- Android's metadata lists GPL among the licences of the whole Mesa tree. None of the contributing files has a GPL header.
- Line tables can attribute a macro to the file that uses it. The separate header check covers the six files above. Other headers and generated code still need review.
- Our patch is Apache-2.0.
- The other libraries in the composer's APEX module are Google's unchanged binaries.

We [checked the Clang dependency records](../Android/Image/release/README.md#check-display-composer-inputs)
for 186 native objects in a standalone build of the patched service.
The service matched the pinned binary byte for byte. Of 1,797 distinct
input paths, 39 had individual credits in the supplement. The other
1,758 included 114 generated files and 908 files under the Clang pin.
Every path outside the pinned trees was generated. These counts measure
compiler inputs. Project notices can cover many paths, and the linker
can discard unused code.

### Kernel and modules

The version string identifies the source.

- `g7db742ad9d16` is the start of the `kernel/common` commit `7db742ad9d16a7d148b90d8d776f0dcf046bd2c0`.
- `ab16041044` is Android CI build [16041044](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/latest). Its `manifest_16041044.xml` pins every project. The SHA-256 of that manifest is `0e91f61dac064656f940894b9b39c9f819ab3d35d12ad9612cceccc1de333661`.
- `4k` is the page size.

The `boot.img` kernel carries that string. So does each module's `vermagic`. The `vendor_boot` ramdisk holds 20 copies, `vendor_dlkm` holds 44 and `system_dlkm` holds 105. Eight modules appear in both the ramdisk and `system_dlkm`, leaving 161 distinct modules. The [offline comparison](../Android/Image/release/README.md#check-the-kernel-and-modules) matched all 169 paths and hashes to the original target files. Counting copies, their licence tags read `GPL` (109), `GPL v2` (37), `Dual BSD/GPL` (22) and `GPL and additional rights` (1). Each module's `scmversion` names its source commit.

A distributor has to provide the complete source for this exact build.

| Project | Commit | Covers |
| --- | --- | --- |
| `kernel/common` | `7db742ad9d16a7d148b90d8d776f0dcf046bd2c0` | The kernel and 156 modules in 164 locations |
| `kernel/common-modules/virtual-device` | `138b39b97781f34fe3cbfccad59e32a7dd0d3a5f` | 4 modules |
| `platform/external/virtio-media` | `c8d880c2ac0aa5bbf309cf64d61d3852f99e2b25` | `virtio-media.ko` |
| `kernel/build` | `e87de61feda6df60866f0921fc19917c6ae3a498` | Build scripts |

The [kernel and bootloader notices](../ThirdParty/Android/Boot.md) preserve the Linux system call exception and GPLv2 texts for all three kernels, plus the U-Boot terms and five external drivers' notices. The seven `virtio-media` source files offer BSD-3-Clause or GPL-2.0+. Its project licence assigns GPLv2 to the driver directory. Keep the driver source available and review both records.

Use the kernel build's [manifest](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/1/raw/manifest_16041044.xml) for all 58 projects. The Android platform manifest selects a different revision of `virtio-media`. Preserve the [kernel](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/1/raw/BUILD_INFO) and [virtual-device](https://ci.android.com/builds/submitted/16041044/kernel_virt_aarch64/1/raw/BUILD_INFO) build commands, module lists and toolchain pins.

The [generated kernel configuration](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/1/raw/kernel_aarch64_dot_config) has SHA-256 `8ecb5ed3a03159b694332948739c6f8333a7abcd649da770394b9946979d1831`. It matched `META/kernel_configs.txt`, the configuration embedded in `BOOT/kernel` and the one in the finished `boot.img`.

On 29 December 2026 we [rebuilt the phone kernel and drivers](../Android/Image/release/README.md#rebuild-the-phone-kernel-and-drivers)
and [compared them](../Android/Image/release/README.md#compare-a-phone-kernel-build)
with the pinned target files. The generic kernel matched the published
configuration, symbol map, symbol versions and header archive. The only
differences in the 43,203,072-byte kernel were the 20-byte GNU build ID
and 1,324-byte public certificate. All 105 generic modules matched before
signing. All five external modules matched byte for byte.

For the virtual device we started from a fresh `gki_defconfig`, then
applied `virtual_device_core.fragment`, `virtual_device.fragment` and
`aarch64.fragment` in order. Android's configuration checker accepted
the result. The expanded configuration hash in the comparison script
comes from our build. The [virtual device rule](https://android.googlesource.com/kernel/common-modules/virtual-device/+/138b39b97781f34fe3cbfccad59e32a7dd0d3a5f/BUILD.bazel#348)
leaves [`keep_dot_config` off](https://android.googlesource.com/kernel/build/+/e87de61feda6df60866f0921fc19917c6ae3a498/kleaf/impl/kernel_build.bzl#235).
Its [published configuration](https://ci.android.com/builds/submitted/16041044/kernel_virt_aarch64/1/raw/kernel_aarch64_dot_config)
matches the generic kernel. All 156 in-tree modules in Android's
[`modules.load`](https://ci.android.com/builds/submitted/16041044/kernel_virt_aarch64/1/raw/modules.load)
matched the paths and order in our device build's `modules.order`.

Two clean builds produced the same stripped bytes for all 161 modules.
The kernel's public certificate and build ID changed between builds.

All 51 drivers built from the kernel tree for that device matched outside
the BPF Type Format (BTF) section, its length and the section table offset.
With pahole 1.27 and `--reproducible_build`, 50 had the same types, names
and references in a different order. The Wi-Fi driver, `cfg80211.ko`,
had 5,553 types against Android's 5,561. In a separate test we ran pahole
on the same linked driver 32 times with six workers and its default
ordering. One run matched the types and references after reordering.
Four more runs with `--reproducible_build` all gave 5,553 records.

The two clean builds have 192 fewer bytes of BTF than Android's module.
The string tables match and each module has 1,804 functions. In a separate diagnostic
we traced 22 references in `mlme.c` to equivalent local and kernel
`net_device` pointers. Accounting for these references, a local prototype
for `cfg80211_get_drvinfo` and the kernel's prototype for `dev_hold`
let us match the graphs after merging six duplicate function prototypes
and three pointer records. This explains the difference in record counts.
The standard build comparison reports `unresolved` for that driver.

On 30 December 2026 we [replayed the device driver build](../Android/Image/release/README.md#replay-the-device-driver-build)
from both sets of local objects. Android's pahole 1.27 and a build from
its pinned sources first reproduced the same shorter Wi-Fi module. We
then changed only how the DWARF loader schedules the 317 compilation
units. All 51 drivers matched Android byte for byte in both runs,
8,266,048 bytes in total. The 2,208,496-byte Wi-Fi driver now had all
5,561 type records. Its SHA-256 was
`2b6712370f3ee92e57803e3b5ac7e01deec2ae9eb3a1742ee7314ee993422276`.
We separately checked all 169 installed module paths in the image signed
with test keys against the original target files.

The module hashes in Android CI's [system](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/installed-files-system_dlkm.json), [vendor](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/installed-files-vendor_dlkm.json) and [ramdisk](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/installed-files-vendor-ramdisk.json) lists also match the build records. The [generic kernel build](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/1/raw/multiple.intoto.jsonl) accounts for 105 system copies and eight in the ramdisk. The [virtual-device build](https://ci.android.com/builds/submitted/16041044/kernel_virt_aarch64/1/raw/multiple.intoto.jsonl) accounts for 44 vendor copies and 12 in the ramdisk. This compares the recorded hashes. We have not verified the signatures on those records.

### The virtualisation module

`com.android.virt.apex` is AOSP's virtualisation module. It takes 67,112,960 bytes in the original target files and 67,190,784 bytes in the test release after signing. A second module, `com.android.compos.apex` of 5,083,136 bytes, sits in `system_ext`.

| Inside `com.android.virt.apex` | Version | Bytes |
| --- | --- | --- |
| `etc/fs/microdroid_kernel`, **GPL** | `6.12.77-android16-6-g6302a0abb9ea-ab15373265` | 12,857,344 |
| `etc/u-boot.bin`, **GPL** | `2025.01-g9d63f7b17f69-ab16106771` | 769,192 |
| `etc/fs/microdroid.img`, the Microdroid system image | From the platform build | 29,949,952 |
| Two initrds and a vbmeta | From the platform build | |

The release tool re-signs the module. Anyone distributing it must also provide source for its GPL contents. Preserve the manifest, build rules and configuration for each target below. Check kernel payloads separately from the verified boot metadata that signing changes.

- [Microdroid build 15373265](https://ci.android.com/builds/submitted/15373265/kernel_microdroid_aarch64/latest/raw/BUILD_INFO) uses `microdroid_defconfig` and `kernel/common` at `6302a0abb9ea64263f0297145ba7c13819e4313e`. Its manifest SHA-256 is `de02909db92e73f919d38f970d1eacacb1b01fa91aafac2f3906dd927a9afcc2`.
- The [Cuttlefish U-Boot import](https://android.googlesource.com/device/google/cuttlefish_prebuilts/+/d82bb77122954374065da85ab805a4ff98e22d2e) names [build 16106771](https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/latest/raw/BUILD_INFO). It uses `platform/external/u-boot` at `9d63f7b17f6915f6fccf9f7941df675449466b27` and `qemu_arm64_defconfig` with the crosvm fragments. Its manifest SHA-256 is `ffa17e7bcf5a5b36193f7bee932906933ed06448362f94eaaaabac2e11fa3792`.
- The 4,509,704-byte `system/etc/microdroid_crashdump_kernel` inside the Microdroid image identifies [crashdump build 14882719](https://ci.android.com/builds/submitted/14882719/kernel_crashdump_aarch64/latest/raw/BUILD_INFO). It uses `crashdump_defconfig` and `kernel/common` at `9d9c7472ef9e4400d2d360e19df0fade98591607`. Its manifest SHA-256 is `518b48dc0e706f0e4801957ef8356261144f599971be44fbe56d814041d2a0ed`. The Microdroid and crashdump targets for that build share a manifest but produce different kernels.

On 28 December 2026 the [offline comparison](../Android/Image/release/README.md#check-the-kernel-and-modules) matched all three binaries in both the target files and a release image signed with test keys. The links below give Android CI’s `multiple.intoto.jsonl` records. For the Microdroid kernel the signed boot descriptor covers 12,783,624 bytes. Signing changed the surrounding metadata. The other two hashes cover the complete files.

| Android CI file | SHA-256 |
| --- | --- |
| [Microdroid Image](https://ci.android.com/builds/submitted/15373265/kernel_microdroid_aarch64/1/raw/multiple.intoto.jsonl) | `538cc3aa7b77117d15bf127846b7ee7da8893cf4db94ac84f66d9c7664105dc8` |
| [Crash dump Image](https://ci.android.com/builds/submitted/14882719/kernel_crashdump_aarch64/1/raw/multiple.intoto.jsonl) | `045ecd68cd1e3272464621d3d95d72ffb76323a0ebf2a51fdf39909ea43dc5ec` |
| [u-boot.bin](https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/1/raw/multiple.intoto.jsonl) | `0c667c876f822bc6effbec47d6b10489b8654f45364402450077134614095080` |

On 29 December 2026 the [two kernel rebuilds](../Android/Image/release/README.md#rebuild-both-nested-kernels)
matched all 12,783,624 bytes of the Microdroid kernel and all 4,509,704 bytes
of the crash dump kernel. The comparison covers the unsigned kernel payload
before Android adds its verified boot metadata. Keep both source trees,
their manifests, build scripts and configurations available for distribution.

The [bootloader rebuild](../Android/Image/release/README.md#rebuild-the-stock-bootloader)
matched the complete U-Boot binary and symbol map. Its link map places
both boot configuration functions in `libxbc/libxbc.o`. Android marks the
prebuilt GPL-2.0-only and the library Apache-2.0. Resolve the
[licence question](../ThirdParty/Android/Boot.md#boot-configuration-needs-a-licence-review)
before distribution.

Android initialises the framework even when the phone cannot start a VM.
The [source comparison](../Android/Image/reduced-virt.md) keeps the framework
and asks AOSP to leave out Microdroid, both of its kernels and U-Boot.
The three outer files above total 43,576,488 bytes (41.6 MiB). That includes
the crash dump kernel inside the system image. Download sizes will differ.
The reduced phone booted and passed the AppSearch check but failed
[Android's AVF vendor requirement](../Android/Image/reduced-virt.md#vendor-compatibility)
in a private test. Keep the full module as the default.

Keep source and notices for every distributed build that contains those
binaries, including older releases. Only drop them from the list for a new
build after checking the finished images for other copies. The main Android
kernel, its modules and the remaining userspace still need their own review.
This choice changes neither Emulatte's Apache 2.0 licence nor permission to
ship Google apps.

### Microdroid programs and libraries

On 29 December 2026 the [offline inventory](../Android/Image/release/README.md#find-nested-vm-components-in-a-signed-image)
matched 104 arm64 ELF files in the test-signed image to Android CI build
`17174557`. The system contained 86 files, its runtime APEX another 11 and
the crash dump ramdisk five. The two initrds each contained an identical
copy of `init`. The 99 distinct hashes map to 94 build modules in 31 projects.
Keep the module list and platform manifest with the report.

The [Clang build manifest](https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+/f2a51799ed27862d57ebe4e6411f4d6b41f89dd7/clang-r596125/aosp_manifest_15682573.xml)
pins the LLVM and NDK revisions for `libc++.so` and
`libclang_rt.hwasan-aarch64-android.so`. The
[Microdroid runtime notice](../ThirdParty/Android/Microdroid/LLVM/NOTICE)
identifies both prebuilts by ELF build ID and adds the DWARF and NDK
startup credits. Check the linked objects and patches against the final build.

Of the 86 system files, 68 also appeared byte for byte elsewhere in the
signed phone image. The original phone build shared one more. The release
tool [removes the phone's copy of strace](../Android/Image/release/removed.txt)
but leaves the copy in Microdroid. All 11 runtime files matched the phone.

The [strace inventory](../ThirdParty/Android/Microdroid/strace/README.md)
identifies the nested executable and its four shared libraries. Both
Android notice files include the project's licence. The supplement adds
the contributor list and credits from 229 source files. The build lists
two static libraries. Check which archive members the linker kept.

Microdroid's `system/etc/mkshrc` also matches the phone and vendor copies
and the [389-byte source script](https://android.googlesource.com/platform/external/mksh/+/f123c9992710311a165e597895b2653169454a4e/mkshrc).
We found the [mksh notice](https://android.googlesource.com/platform/external/mksh/+/f123c9992710311a165e597895b2653169454a4e/NOTICE)
under `578fa9fabdbf1b10a209eed43b898514` in both partition indexes and
the virtualisation module's HTML. The 3,088 bytes match after decoding
the HTML and removing its surrounding whitespace.

The [Microdroid build](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/microdroid/Android.bp#86)
installs three e2fsprogs tools and seven libraries. All three tools load
`libext2fs.so`, `libext2_e2p.so` and `libext2_blkid.so`. The 12 C files in
[blkid](https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/blkid/Android.bp#24)
name the GNU Lesser GPL without a version. Both files in
[libext2_misc](https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/misc/Android.bp#30)
name the GNU Library GPL version 2. The [quota library](https://android.googlesource.com/platform/external/e2fsprogs/+/41ffd36afa6e3b01805bb0af457adbdddfd3a4ac/lib/support/Android.bp#14)
includes `devname.c` and `plausible.c`, whose headers name the GNU Public
License. Keep the full e2fsprogs project and check the terms for each library.

The [e2fsprogs source inventory](../ThirdParty/Android/Microdroid/e2fsprogs/README.md)
traces 187 C files and 63 local headers. The Microdroid builds of `e2fsck`
and `mke2fs` list the quota library as a shared dependency. Other variants
link it statically. Check which objects the final binaries contain before
applying the terms in the [file credits](../ThirdParty/Android/Microdroid/e2fsprogs/CREDITS).

[`authfs`](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/guest/authfs/Android.bp#20)
and [`zipfuse`](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/guest/zipfuse/Android.bp#15)
use [crosvm's Rust FUSE library](https://android.googlesource.com/platform/external/crosvm/+/bf4364a7e23ef770fa980db2ba75d2fbb813414d/fuse/Android.bp),
which declares BSD-3-Clause. Both files contain paths to its server and
worker sources. Neither lists MediaProvider's `libfuse.so` as a dependency.

The [FUSE supplement](../ThirdParty/Android/Microdroid/FUSE/NOTICE) adds
two ChromiumOS notices from the Rust sources. The APEX already includes
the crosvm licence. The debug information in `authfs_service` identifies
[`shared_child` 1.1.1](../ThirdParty/Android/Microdroid/Rust/shared_child/NOTICE).
Both `zipfuse` and `microdroid_manager` name files from
[`zip`, `flate2` and `zlib-rs`](../ThirdParty/Android/Microdroid/Rust/zip/NOTICE).
The build rules also name [Rust protobuf and protobuf-support](../ThirdParty/Android/Microdroid/Rust/protobuf/NOTICE).
Check their contribution against the final link maps.

### Android Terminal guest media

The full virtualisation module includes `VmTerminalApp.apk`. Its
`assets/cidata.iso` comes from a separate
[build](https://android.googlesource.com/platform/packages/modules/Virtualization/+/02a88bc1a52142cf0cc0c1ea43f1e12681824773).
The [import script](https://android.googlesource.com/platform/packages/modules/Virtualization/+/02a88bc1a52142cf0cc0c1ea43f1e12681824773/android/TerminalApp/fetch-cidata.sh)
names `debian_cidata_arm64.iso` from `cf_arm64_only_phone-trunk_staging-userdebug_musl`.
Both the stock and test-signed phone images report build `16043602`.
Their 12,087,296-byte assets match the
[arm64 prebuilt](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/android/TerminalApp/assets-arm64/)
with SHA-256 `8f87aa36f09cb11b1014a971f05e970088d24e0f5c616f983c6d0cf069234cd6`.

On 29 December 2026 we checked 38 files in that ISO. Ten are arm64 ELF
files. They include `linux_vm_manager`, three Binder libraries, musl,
libc++, libbase, libcutils, liblog and libutils. All shared libraries named
by their ELF dependency entries are present in the ISO. The
[offline inventory](../Android/Image/release/README.md#find-nested-vm-components-in-a-signed-image)
reports the path, size and SHA-256 of each ELF file.

The remaining 28 files match Android's
[guest setup files](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/debian/cloud-init_config/).
The [packager](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/build/debian/cidata-iso-package.go#130)
filled in the instance ID in `meta-data`. The other 27 match byte for byte.
[Android adapted](https://android.googlesource.com/platform/packages/modules/Virtualization/+/918b2d145fd3050f9f57f8d62dae4fd20dc743f9)
`weston.service` and `weston.socket` from the
[Weston guide](https://gitlab.freedesktop.org/wayland/weston/-/blob/015b3b4d4c05da44a22349ea6e651d1a8f678c59/doc/sphinx/toc/running-weston.rst#L214-255).
Keep the [Terminal notices](../ThirdParty/Android/Terminal/NOTICE),
[Android notice](../ThirdParty/Android/Terminal/AVF/NOTICE),
[Apache licence](../Android/GuestService/LICENSE) and
[Weston permission notice](../ThirdParty/Android/Terminal/Weston/COPYING) together.

All nine other ELF files depend on `libc_musl.so`. Keep the
[musl copyright file](../ThirdParty/Android/Terminal/musl/COPYRIGHT) with the
[source notices](../ThirdParty/Android/Terminal/musl/NOTICE). These include
the binary redistribution terms for regular expressions, maths and other
library routines. The compiler checksums for 1,308 C files in the library's
debug records match the
[Android 17 source tree](https://android.googlesource.com/platform/external/musl/+/c2f20d4cea847d485c2921e289bfc30ccc28c204/).
Assembling the 15 Arm sources with Clang `r596125` and applying seven
relocations reproduced the corresponding code, including `memcpy.S` and
`memset.S`. Confirm the revision against the guest manifest. The
[runtime build](https://android.googlesource.com/platform/external/musl/+/c2f20d4cea847d485c2921e289bfc30ccc28c204/Android.bp#231)
also links Bionic and LLVM code.

The guest's `libc++.so` matches Android's
[clang-r596125 arm64 musl library](https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+/f2a51799ed27862d57ebe4e6411f4d6b41f89dd7/clang-r596125/lib/aarch64-unknown-linux-musl/libc%2B%2B.so)
byte for byte. The [LLVM notices](../ThirdParty/Android/Terminal/LLVM/NOTICE)
include the C++ runtime, unwinder, compiler support and Ryu conversion code.
Debug records identify fmt in `libbase.so` and Bionic code in `libc_musl.so`.
The [native library notices](../ThirdParty/Android/Terminal/Native/NOTICE)
include Bionic's `ScopedFd.h`, the musl startup code in `android/relinterp.c`
and Binder's separate NDK notice. The phone and guest source candidates
have identical copies of the Bionic header and the Binder and libutils notices.

We matched 1,502 distinct file paths and checksums from the debug records
after regenerating 14 Binder files with [AIDL](https://android.googlesource.com/platform/system/tools/aidl/+/679b8d9401ee7f13562da1ee1e94f655a91e8e1e/Android.bp#188)
and using different revisions for seven sources. Six Binder files match
[frameworks/native](https://android.googlesource.com/platform/frameworks/native/+/62dcb63411f6ae8d652b44875af57c98a916ca0c/libs/binder/).
`Unicode.cpp` matches [system/core](https://android.googlesource.com/platform/system/core/+/e3b24cfe765c585e526b0938c53029e6c04805db/libutils/binder/Unicode.cpp).
The phone manifest alone cannot reproduce this guest.

The
[manager build](https://android.googlesource.com/platform/packages/modules/Virtualization/+/52a278e3355aeffb1bd87e355a17a76a75d228a6/guest/linux_vm_manager/Android.bp)
prefers Rust libraries linked into the executable.

The manager's ELF comment identifies Rust 1.96.0-dev, Android toolchain
build 15669187. The [Rust notices](../ThirdParty/Android/Terminal/Rust/NOTICE)
include the standard library copyright page, Unicode terms, compiler
support code and library credits from the
[toolchain sources](https://android.googlesource.com/platform/prebuilts/rust-toolchain/linux-musl-x86/+/b87065e0f940d525c25442427cee3e446156ae44/1.96.0/).
The [toolchain build records](https://android.googlesource.com/toolchain/android_rust/+/b3ad8444a163c951f3822dcd56b251a764a8d929/artifacts/1.96.0/)
include the manifest and Linux build commands. Applying the five Android
patches to [Rust 1.96.0](https://android.googlesource.com/toolchain/rustc/+/ad56dc3c8fba8285a376ac98eee367f525e25bec/)
reproduced the 3,038-file tree `a417006e79027217ef6b2bdd8d9619b299f914db`.
The [frameworks notice](../ThirdParty/Android/Terminal/Frameworks/NOTICE)
comes from [Android's Binder source tree](https://android.googlesource.com/platform/frameworks/native/+/593e3052380a5890d9c5fcefcda1e7275f6a2c01/NOTICE).

There are 60 Rust compilation units under 58 names in the manager's
ELF file symbols. Both `cfg_if` and `libc` occur twice. Of those 58 names,
35 match [candidate crates](../ThirdParty/Android/Terminal/Rust/crates/NOTICE)
whose source trees agree between public builds
[16031245](https://android.googlesource.com/platform/external/rust/android-crates-io/+/8e7ea0ff49cf1ce2566a92cff8c1661f3cfa93b0/crates/)
and [16044224](https://android.googlesource.com/platform/external/rust/android-crates-io/+/35d2ede1b24037a3a2407dfcae0384facc0ae153/crates/).
The export includes source credits from those crates and the separate BSD
notice for the queue in `futures-channel`. File symbols alone cannot identify the exact versions
or all the dependencies linked into the executable.

The [phone software bill of materials](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/latest/sbom/sbom.spdx.json)
has no entry for `cidata` or `linux_vm_manager`. Obtain the matching guest
build manifest and notices, including the statically linked dependencies,
or rebuild the media from recorded sources and check it again. A matching
disk hash alone cannot establish redistribution rights.

### GPL and LGPL userspace

Commits are the first 12 characters of the revision in `manifest_17174557.xml`. The files named are examples.

| Component | Upstream project | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| `iptables`, `ip6tables` | `external/iptables` | `4ee0f9eb2d10` | **GPL-2.0** | None | Source, Text, Notice |
| `ip`, `ss`, `tc` | `external/iproute2` | `98d58311c223`, v4.14.1 | **GPL-2.0** | The release tool drops `ss`. | Source, Text, Notice |
| `dnsmasq` | `external/dnsmasq` | `73d55b872aa3`, 2.51 | **GPL-2.0** or 3.0 | None | Source, Text, Notice |
| `e2fsck`, `mke2fs`, `resize2fs` and libraries, including copies in `vendor_boot` and [Microdroid](#microdroid-programs-and-libraries) | `external/e2fsprogs` | `41ffd36afa6e` | **GPL-2.0** tools, **LGPL-2.0** `libext2fs` and `libe2p`, GPL, LGPL, BSD and MIT terms in other libraries | None | Source, Text, Notice, Relink for LGPL libraries |
| F2FS tools, also in the ramdisk | `external/f2fs-tools` | `d2790e0e582d` | **GPL-2.0**, some files also **LGPL-2.1** | None | Source, Text, Notice |
| `mkfs.exfat`, `fsck.exfat` | `external/exfatprogs` | `4dcfc0a35805` | **GPL-2.0** | None | Source, Text, Notice |
| `sgdisk` | `external/gptfdisk` | `2be101052c17` | **GPL-2.0** | None | Source, Text, Notice |
| `v4l2-ctl`, `v4l2-compliance` | `external/v4l-utils` | `acd456fbf1c3` | **GPL-2.0** tools, **LGPL-2.1** libraries | None | Source, Text, Notice |
| `bpftool` | `external/bpftool` | `dba45f2b25dd` | AOSP lists BSD-2-Clause and **GPL-2.0-only**. See the static libraries below. | None | Source, Text, Notice |
| `libbpf` in the system, Tethering, UprobeStats and `bpftool` | `external/libbpf` | `99f44d5550bd` | The 20 C files in `src` offer BSD-2-Clause or **LGPL-2.1**. Android supplies the BSD terms. | None | Text, Notice under the BSD option. Check linked code separately. |
| `libelf` and its `libeu` dependency | `external/elfutils` | `908287ff6897`, 0.193 | The selected C files offer **LGPL-3.0-or-later** or **GPL-2.0-or-later**. | None | Source, Text, Notice. Review Relink under the LGPL option. |
| `ethtool`, in the tethering module | `external/ethtool` | `20cd76af5d2d` | **GPL-2.0**, with **LGPL-2.1** `libmnl` | None | Source, Text, Notice |
| eBPF programs such as `timeInState.bpf` in `/system/etc/bpf` | `system/bpfprogs` | `7b3627550312` | **GPL-2.0** | None | Source, Text, Notice |
| `libsepol`, linked into `secilc` | `external/selinux` | `f43d51bda8d1` | **LGPL-2.1** | None | Source, Text, Notice, Relink |
| `libexif.so` | `external/libexif` | `d2e45a3cf351` | **LGPL-2.1** | None | Source, Text, Notice, Relink |
| `libnl.so` | `external/libnl` | `2fb958638b29` | **LGPL-2.1** | None | Source, Text, Notice, Relink |
| [`libfec.so`](https://android.googlesource.com/platform/system/extras/+/7ea2595d8a2d0938bcb185f94a373f54b4d1d08f/libfec/Android.bp), also in the ramdisk | `system/extras/libfec` | `7ea2595d8a2d` | Apache-2.0, loads `libfec_rs.so` | None | Text, Notice. See dependency below. |
| [`libfec_rs.so`](https://android.googlesource.com/platform/external/fec/+/90857deb7973c0ca24c79b9c1809fc9667f32c4f/Android.bp#38), also in the ramdisk | `external/fec` | `90857deb7973`, 3.0.1 | The three C files name the **LGPL**. The [project notice](https://android.googlesource.com/platform/external/fec/+/90857deb7973c0ca24c79b9c1809fc9667f32c4f/NOTICE) supplies version 2.1. | None | Source, Text, Notice, Relink |
| WebView, `webview.apk` | [Chromium](https://github.com/chromium/chromium/tree/149.0.7827.5) through `external/chromium-webview` | `d623e7b66d22`, Chromium 149.0.7827.5 | BSD-style, with **LGPL-2.1** parts from FFmpeg and Blink. Full third-party list **not established**. | Re-signed | Source, Text, Notice, Relink |
| Hyphenation data for Armenian, Hungarian, Latvian, Russian and Swedish | `external/hyphenation-patterns` | `487eaf7776fa` | **LGPL** for Armenian and Russian. **LGPL** or **GPL** for Latvian. MPL, **GPL** or **LGPL** for Hungarian. MPL or **LGPL-3.0** for Swedish. | None | Source, Text, Notice |
| `libfuse.so` in `MediaProvider.apk` | `external/libfuse` | `bff1d10a077f` | **LGPL**. Check the version and the separate header terms below. | Library unchanged, APK re-signed | Source, Text, Notice, Relink |
| Other code inside APEX modules | Several | `manifest_17174557.xml` | **LGPL** texts appear in the notices. Which files they cover is **not established**. | Re-signed | **Not established** |
| Nine eBPF programs in UprobeStats | `packages/modules/UprobeStats` | `f5f7b57e52aa` | Apache-2.0 headers and `GPL` loader tags | Programs unchanged | **Not established** |

The AOSP project for the prebuilt WebView APK declares only a Unicode licence.
WebView has no exact path in the partition index.

Chromium [pins FFmpeg](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/DEPS#519)
at `4d96f67ec9ee`. Both Android configurations specify LGPL 2.1 or later.
In the prebuilt, the decoder, parser and demuxer tables match the Chrome
lists for [ARM64](https://chromium.googlesource.com/chromium/third_party/ffmpeg/+/4d96f67ec9ee29071a096ff222edc03b80326b04/chromium/config/Chrome/android/arm64/)
(15, 7 and 7 entries) and [ARM Neon](https://chromium.googlesource.com/chromium/third_party/ffmpeg/+/4d96f67ec9ee29071a096ff222edc03b80326b04/chromium/config/Chrome/android/arm-neon/)
(14, 6 and 7). Both include AAC. Only ARM64 lists the H.264 decoder and
parser. The decoded FFmpeg credit matches all 46,468 bytes of
[CREDITS.chromium](https://chromium.googlesource.com/chromium/third_party/ffmpeg/+/4d96f67ec9ee29071a096ff222edc03b80326b04/CREDITS.chromium).
The [generator](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/media/ffmpeg/scripts/generate_gn.py#1069)
combines sources across configurations.

The [WebView comparison](../Android/Image/release/README.md#save-webview-credits)
matched all 882 non-signature entries in the AOSP prebuilt, the target files
and the signed test image. They include native libraries for `arm64-v8a`
and `armeabi-v7a`. Resource 41561 contains 843 credits under 830 titles.
The HTML is identical in all three copies, 20,685,530 bytes with SHA-256
`d60dfd89d622bc601f9d90cddce9c5c01e6206a6190c90e29a968904b8f70fa3`.
Chromium's [credits generator](https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/components/resources/BUILD.gn#153)
scans directories. A credit alone cannot tell us which code went into the APK.

Review `webview-credits.bin` from the [supplemental export](../Android/Image/release/README.md#collect-supplemental-notices)
offline as UTF-8 text. Run
`grep -nF '<span class="title">' webview-credits.bin` to list titles by line
number. Read the next `<pre>` block for each match. Decode HTML character
references once in both fields. Twelve titles repeat and six have different
texts. The [show and hide controls](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/components/webui/about/resources/about_credits.css#114)
need a `chrome://` stylesheet. Of the 843 homepage links, 819 use HTTP or
HTTPS and 24 contain placeholders.

Check missing or damaged text against the pinned sources. The original
HTML contains 129 `U+FFFD` replacement characters in 17 entries. Sixteen
[Android dependency files](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/third_party/android_deps/autorolled/committed/libs/)
already contain 128 of them. Chromium's [UTF-8 reader](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/tools/licenses/licenses.py#469)
replaced byte `0xA9` in the second [FreeType entry](https://pdfium.googlesource.com/pdfium/+/d5960c8270a7d06203316c2d6f0ba606547fdb07/third_party/freetype/FTL.TXT#51).
The [`better_any` entry](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/third_party/rust/chromium_crates_io/vendor/better_any-v0_2/LICENCE-Apache)
contains only the path `../LICENCE-Apache`. The supplement includes
[the upstream text and its source record](../ThirdParty/Android/WebView/Rust/better_any/NOTICE).

Rebuilding [ICU 78.2](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/DEPS#2288)
with [Chromium's Android filters](https://chromium.googlesource.com/chromium/deps/icu/+/ff7995a708a10ab44db101358083c7f74752da9f/filters/android.json)
reproduced all 2,423 entries in the prebuilt's `icudtl.dat` byte for byte.
The 9,334,064 bytes have SHA-256
`6bedcab676021e90a07eb9adbb58f01181502437c2d1ceab4ee0e09f76ef7f5f`.
The ICU credit matches the [upstream licence](https://chromium.googlesource.com/chromium/deps/icu/+/ff7995a708a10ab44db101358083c7f74752da9f/LICENSE).
The [supplement](../ThirdParty/Android/WebView/NOTICE) preserves the separate
CLDR 48 copyright years and the original copyright sign in FreeType's example.

Both WebView libraries contain six tables from the
[pinned V8 sources](https://chromium.googlesource.com/v8/v8/+/5a0cd8bf1802ad5130b3e21808a947bfe595c254/third_party/).
The WebView credits omit separate entries for the UTF-8 decoder and
glibc. The [V8 supplement](../ThirdParty/Android/WebView/V8/NOTICE)
records each table's offset in both libraries and preserves the MIT
and LGPL texts. Determine how recipients can rebuild and relink the
glibc parts under LGPL 2.1 or later.

Both statements in the [AOSP provenance file](https://android.googlesource.com/platform/external/chromium-webview/+/d623e7b66d22b878a13763e88c9b154bab22438f/149.0.7827.5/arm64/webview.apk.intoto.jsonl)
name the prebuilt SHA-256 `61017c2a3ca20fb7018ae72a5a9303d31bc9c151848bda9d09bc132617049b95`.
We decoded them without verifying their signatures. The first lists 71
build inputs but omits the GN arguments. The second references an SPDX
inventory with SHA-256 `040b393f4d8650f8616781abdfb0658656497adb662c2447c15f8640fb05ad11`.
Obtain that inventory and the effective arguments before relying on them.

For a candidate rebuild, start with [Chromium 149.0.7827.5](https://chromium.googlesource.com/chromium/src/+/e11828fd7b797af0ed52d4c775057d590240f2d5/DEPS)
and the tag's [AOSP build options](https://chromium.googlesource.com/chromium/src/+/refs/tags/149.0.7827.5/android_webview/docs/aosp-system-integration.md#choosing-build-options).
Build `system_webview_apk` for ARM64 with both ABIs. Save the resolved GN
arguments, dependency list and link maps. Check the FFmpeg configuration,
then demonstrate a rebuild with modified FFmpeg and Blink code and verify
the resulting libraries for both ABIs.

The notice scan found the uppercase GNU Lesser or Library General Public License phrase in 21 of the 91 APEX notices. The earlier inventory counted 24 modules with LGPL texts. A literal search can miss formatted text and match a passing reference. Neither count identifies the covered files.

The eight ARM64 copies of `libexif` and `libnl` in the VNDK modules matched
the [pinned prebuilt Git objects](../Android/Image/release/README.md#compare-vndk-libraries-with-the-pinned-binaries)
in both the original and test-signed images.
These libraries come from older Android releases. Three Android Packet
Filter tools also load `libnl`.

| VNDK | Candidate libexif source | Candidate libnl source | Isolated rebuild |
| --- | --- | --- | --- |
| [31](https://android.googlesource.com/platform/prebuilts/vndk/v31/+/f3c2b552ffd9defcd96f57c2baa5df25aa0617ac) | [5822397721c5](https://android.googlesource.com/platform/external/libexif/+/5822397721c530271d893b5956fc5309d7a737fe/Android.bp) | [f86977f211e9](https://android.googlesource.com/platform/external/libnl/+/f86977f211e91cdbb0d427254e1652df59e66ac0/Android.bp) | Only the 16-byte GNU build ID differs in each library. |
| [32](https://android.googlesource.com/platform/prebuilts/vndk/v32/+/c7d53be054dd32e9d31f1b048982019fb61dd8c2) | [96de2a2d442e](https://android.googlesource.com/platform/external/libexif/+/96de2a2d442ea4e752830847b48ef1463c1c6b40/Android.bp) | [538d298871f9](https://android.googlesource.com/platform/external/libnl/+/538d298871f9c077f2491d6532e90263ac009c78/Android.bp) | Only the 16-byte GNU build ID differs in each library. |
| [33](https://ci.android.com/builds/submitted/17293813/vndk/1/raw/manifest_17293813.xml) | [fbf78f2c2ee7](https://android.googlesource.com/platform/external/libexif/+/fbf78f2c2ee7a903bf1f803ab052242b38dbb4f7/Android.bp) | [6f73865bc621](https://android.googlesource.com/platform/external/libnl/+/6f73865bc621037b286288c5adc365e1717aa0b0/Android.bp) | Stripped libraries and supplier debug files match byte for byte. |
| [34](https://ci.android.com/builds/submitted/17174556/vndk/1/raw/manifest_17174556.xml) | [32aeb20cdcec](https://android.googlesource.com/platform/external/libexif/+/32aeb20cdcec4e7ee65824622ef98f136fa7b6b2/Android.bp) | [7523b7d9f2c3](https://android.googlesource.com/platform/external/libnl/+/7523b7d9f2c3977a400d162670a8c0bc8eaa94b0/Android.bp) | Stripped libraries and supplier debug files match byte for byte. |

For 31 and 32, regenerating all 233 versioned Bionic headers reproduced
the supplier headers. Even the compressed debug data matches. The linker
computes the ID before stripping. We still need the original manifests
and unstripped binaries to trace the difference. The manifests for 33 and
34 document later builds with matching inputs. They cannot establish which
revisions the original importer used.

The signed system and `vendor_boot` contain identical copies of each FEC
library. `update_engine` and `update_engine_sideload` load both. `vold`
loads `libfec_rs.so` directly. Both copies of `libfs_mgr.so` and the system's
`libfs_mgr_binder.so` load `libfec.so`. The [first-stage init rules](https://android.googlesource.com/platform/system/core/+/f27a8b52f9bf2b6c185c244ea0d7373df6ecfd8a/init/Android.bp#491)
also list both libraries as static inputs, including for Microdroid. Check
the link maps to see which objects reached each executable.

The system notice index assigns Apache 2.0 to `libfec.so` and LGPL 2.1
to `libfec_rs.so`. It omits Phil Karn's credit. The
[supplemental notice](../ThirdParty/Android/FEC/NOTICE) preserves the
credits from the FEC sources and the terms for the `libavb` code that
Android builds into `libfec.so`. The export also includes the
[LGPL 2.1 text](../ThirdParty/Android/libfuse/LGPL2.txt).
Before distribution, supply the corresponding library source and build
files. Test an interface-compatible replacement in both the system and
recovery images.

For a static library such as `libsepol` in `secilc`, check that the supplied source or object files, build scripts and terms let a recipient relink the program. Test the result on the signed system.

`zstd`, `libcap` and FreeType offer GPL as one of two choices. We take the other licence.

### MediaProvider and libfuse

In the test release, `com.android.mediaprovider.apex` contains `priv-app/MediaProvider@CP4A.261205.010/MediaProvider.apk`. All five ARM64 libraries in the APK matched the original bytes. The [JNI build rule](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/09e526d23570781660a430bcde6ddabb11c8eb5f/jni/Android.bp#44) names `libfuse` as a shared library. The installed `libfuse_jni.so` lists `libfuse.so` in `DT_NEEDED`. The latter has SHA-256 `1e3d39071f29c2e3c74c3c4d4b55f5d270a1db79068e745e37d1228f6c586ecc`.

The [project licence](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/LICENSE) specifies LGPL 2.1 for the library and its includes. The [14 C sources](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/Android.bp#94) say LGPLv2. [`fuse_kernel.h`](https://android.googlesource.com/platform/external/libfuse/+/bff1d10a077f01c4a773e7cf46bf80bd8c7c3d01/include/fuse_kernel.h#1) separately offers a BSD-2-Clause option. Confirm the applicable texts and how a recipient can run a modified library in the signed image.

The APEX notice assigns only the Apache text to the APK. We found no libfuse or Szeredi credit in the module notice, the ten licence and notice entries inside the APK or the four partition indexes. The extra text attached to the module in the system index directs readers to Google's source request page. The partition indexes associate the LGPL 2.1 text with `libnl`, `libfec_rs.so` and Armenian hyphenation data.

The [supplemental files](../ThirdParty/Android/libfuse/) preserve the project licence, the LGPL 2.1 text and the notices from 14 C files and 11 headers. The [upstream clarification](https://github.com/libfuse/libfuse/commit/e8bcd8461ce7dfdc7366f44bad8d855696e73c3b) explains why the headers refer to `COPYING.LIB`. Before distribution, supply the corresponding source and [test a compatible replacement](../ThirdParty/Android/libfuse/README.md#check-a-replacement-library) through the signed APK, APEX and verified boot chain.

### eBPF programs outside the system directory

The 20 programs below matched the original bytes after signing. Their 15 distinct C sources have Apache-2.0 headers. Each program's notice entry points to the Android Apache text.

| Installed location | Pinned source | Programs | ELF licence field |
| --- | --- | ---: | --- |
| `com.android.tethering/etc/bpf/mainline/` | [Connectivity](https://android.googlesource.com/platform/packages/modules/Connectivity/+/0aadd7d299818ab59e0b8e231dd280e5bf214e2e/bpf/progs/Android.bp#149) builds two variants of each of five sources. | 10 | `Apache 2.0` |
| `/vendor/etc/bpf/filterPowerSupplyEvents.o` | [Health service](https://android.googlesource.com/platform/hardware/interfaces/+/ad6c3f901a7d9bcd7129c59c6b2bd59348c8e356/health/utils/libhealthloop/filterPowerSupplyEvents.c) | 1 | `Apache 2.0` |
| `com.android.uprobestats/etc/bpf/uprobestats/` | [UprobeStats](https://android.googlesource.com/platform/packages/modules/UprobeStats/+/f5f7b57e52aa4f3515bc8d33a7c40a15e3ba294f/bpf/progs/) | 9 | `GPL` |

The [Android 17 release flag](https://android.googlesource.com/platform/build/release/+/1dd4bb079b8d31788dded6bb16758b868944e225/flag_values/cp4a/RELEASE_UPROBESTATS_LIBBPF.textproto) selects the [nine UprobeStats programs](https://android.googlesource.com/platform/packages/modules/UprobeStats/+/f5f7b57e52aa4f3515bc8d33a7c40a15e3ba294f/apex/Android.bp#67). All nine C files explicitly set the `license` section to `GPL`. We read that value back from every installed object. Three sources call `bpf_probe_read_user` directly. The [shared Java helpers](https://android.googlesource.com/platform/packages/modules/UprobeStats/+/f5f7b57e52aa4f3515bc8d33a7c40a15e3ba294f/bpf/headers/include/uprobestats_java_helpers.h#60) also call it.

The [kernel](https://android.googlesource.com/kernel/common/+/7db742ad9d16a7d148b90d8d776f0dcf046bd2c0/kernel/trace/bpf_trace.c#189) marks this helper GPL-only. The [loader checks licence compatibility](https://android.googlesource.com/kernel/common/+/7db742ad9d16a7d148b90d8d776f0dcf046bd2c0/Documentation/bpf/bpf_licensing.rst#61). The tag gives no GPL version and leaves the distribution terms for the objects unresolved. Retain the sources, included headers and build rules for review alongside the Apache notices.

The [build rules](https://android.googlesource.com/platform/packages/modules/UprobeStats/+/f5f7b57e52aa4f3515bc8d33a7c40a15e3ba294f/bpf/progs/Android.bp#17) and the [CI module list](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/module-info.json) agree on all nine files. The nine C sources and five [local headers](https://android.googlesource.com/platform/packages/modules/UprobeStats/+/f5f7b57e52aa4f3515bc8d33a7c40a15e3ba294f/bpf/headers/include/) they use carry Apache 2.0 notices from 2025 or 2026. We found no separate GPL grant in those files.

[Soong](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/bpf/libbpf/libbpf_prog.go#194) supplies [libbpf's headers](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/src/bpf_helpers.h#1). The project offers LGPL 2.1 or [BSD-2-Clause](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/LICENSE.BSD-2-Clause#10). The UprobeStats notice includes the Libbpf Authors' BSD text and matched byte for byte before and after test signing. Check attribution separately for [`bpf_helper_defs.h`](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/src/bpf_helper_defs.h#1). The [import script](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/scripts/sync-kernel.sh#284) generates it from a [Linux header](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/include/uapi/linux/bpf.h#1) marked `GPL-2.0 WITH Linux-syscall-note`. The generated file has no licence line.

The [SPDX inventory](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/sbom/sbom.spdx.json) lists the APEX as a whole. Android's [SPDX writer](https://android.googlesource.com/platform/build/+/db2af4273fbe327f4d082f92e42193fbbedc3d1b/tools/sbom/sbom_writers.py#377) joins the [two APEX entries](https://android.googlesource.com/platform/packages/modules/UprobeStats/+/f5f7b57e52aa4f3515bc8d33a7c40a15e3ba294f/apex/Android.bp#90) with `OR`. The second entry, [`opensourcerequest`](https://android.googlesource.com/platform/build/soong/+/dd2b84ae971545ef09410d658e19cc83722e4c9a/licenses/opensourcerequest), only explains how to request source from Google. It gives no distribution terms for the nine programs.

### Static libraries in Android's BPF tools

Android links `libelf` into [bpftool](https://android.googlesource.com/platform/external/bpftool/+/dba45f2b25ddb746b6823b2f874b51babd554fea/Android.bp#53), [libbpf](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/Android.bp#117) and [the UprobeStats library](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/Android.bp#165). The [libelf rule](https://android.googlesource.com/platform/external/elfutils/+/908287ff6897e618f7a484126d06c61ab49e2126/Android.bp#94) includes [libeu](https://android.googlesource.com/platform/external/elfutils/+/908287ff6897e618f7a484126d06c61ab49e2126/lib/Android.bp#5). We checked the licence headers of the 116 libelf and eight libeu C files those rules select. The [libbpf BSD terms](https://android.googlesource.com/platform/external/libbpf/+/99f44d5550bd814e0cebc3b7de0f5172e43e0215/LICENSE.BSD-2-Clause) cover a separate dependency.

Four files in the signed test image contain all 51 consecutive messages from [elf_error.c](https://android.googlesource.com/platform/external/elfutils/+/908287ff6897e618f7a484126d06c61ab49e2126/libelf/elf_error.c#55). Each file matched the original target files byte for byte.

| File | Where we found the notices |
| --- | --- |
| `/system/bin/bpftool` | The system index lists the tool's BSD and GPLv2 texts. |
| `/system/lib64/libbpf.so` | Its system entry has the full Libbpf Authors BSD text only. |
| `com.android.tethering/lib64/libbpf.so` | The module notice contains the libbpf BSD text and all four elfutils licence files. |
| `com.android.uprobestats/lib64/libbpf_trimmed_uprobestats.so` | The module notice contains the same five texts. |

We decoded the character references inside the system XML's CDATA sections and compared the texts after folding whitespace. Media and MediaProvider have those five texts too. A notice alone cannot identify which code survived linking. The message search also cannot rule out other copies. Check the final build's link records to see which files contributed code.

Review the licence choice for each combined binary. Under the LGPLv3 static linking option, provide the library source and application code needed to relink with a modified library. Check whether installation information is required and test the rebuilt files through package signing and verified boot. Under the GPL option, check compatibility and corresponding source for the whole covered work.

### What a binary distribution of the image has to provide

1. The source of all three kernels and the modules, with build scripts and configuration.
2. The U-Boot source, including the matching `libxbc` and `libfdt` projects, configuration fragments and build scripts.
3. The source of each GPL and LGPL project in the userspace table at the pinned commit, with its build files. For WebView that means the Chromium source for the tag and its dependencies.
4. Equivalent access to the corresponding source alongside the image download. Check each licence before relying on a written offer instead.
5. The licence texts and notices, including the ones the image leaves out.

The [offline source export](../Android/Image/release/README.md#collect-kernel-and-bootloader-sources-for-review) collects the pinned sources, manifests, scripts and notices for the three kernels, drivers and U-Boot. Check them against the binaries we choose to ship. Collect the userspace sources and relinking materials separately.

Keep our own copy of the manifests and sources. A link to Google's servers can stop working. The APEX notices point readers to Google's [source request page](https://source.android.com/opensourcerequest). That is Google's offer and does not replace ours.

### Redistributing the CI build

Keep the CI-derived image private. Google's [Cuttlefish guide](https://source.android.com/docs/devices/cuttlefish/get-started#launch) tells developers how to download and run this target. The [CI terms link](https://ci.android.com/terms) led to [Google's general terms](https://policies.google.com/terms#toc-software) on 28 December. The Australian version restricted distribution of Google software and recognised that open-source terms can override parts of the agreement. We found no express grant covering redistribution of the whole image.

The [SPDX inventory](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1/raw/sbom/sbom.spdx.json) records `NOASSERTION` for the product's declared licence. That leaves the question open. Its [CC0 data licence](https://spdx.github.io/spdx-spec/v2.3.1/document-creation-information/#62-data-license-field) covers the inventory itself.

The proposed public build uses the [AOSP phone product](../Android/Image/README.md#source-revisions) with the `user` variant. Check what it actually includes. A source build still imports binaries, including the kernel, WebView and AndroidX. Preserve their provenance or replace them with builds from known sources. Repeat the notice and source checks on the final signed image.

[Google Mobile Services](https://www.android.com/gms/), including Google Play, require separate rights. Google's [compatibility FAQ](https://source.android.com/docs/compatibility/compatibility-faq) lists compatibility as a prerequisite for requesting a licence. Passing compatibility tests gives no automatic right to bundle Play.

### Android SDK notices

The indexes reference the [10 April 2009 Android SDK agreement](https://android.googlesource.com/platform/prebuilts/sdk/+/a4fe57362cba2d33571a7ade0d96d84ba6d5f6b7/NOTICE#50) at 36 paths. Section 3.3 restricts redistribution. Section 3.4 assigns open-source components to their own licences. The [SDK build rules](https://android.googlesource.com/platform/prebuilts/sdk/+/a4fe57362cba2d33571a7ade0d96d84ba6d5f6b7/Android.bp#8) warn that the project applied licence labels broadly. Review each component.

| Paths | What the signed test image contained |
| ---: | --- |
| 23 | APKs. All 32,931 entries outside the signing files matched the original names and uncompressed bytes, including all 23 DEX files. |
| 2 | Unchanged AndroidX Window Extensions and Sidecar JARs. |
| 4 | Unchanged ODEX and VDEX files for those JARs. The OAT locations and DEX signatures matched the JARs, as did the checksums in OAT and VDEX. |
| 6 | Unchanged symlinks to matching native libraries in `/product/lib64`. |
| 1 | The index still names `ThreadNetworkDemoApp.apk`. The app was absent. |

The [offline trace](../Android/Image/release/README.md#trace-sdk-library-inputs) followed static links from 73 stock product paths to 379 intermediate files. Of the 372 carrying the SDK licence label, 350 had the SHA-1 of an empty file. The graph describes build dependencies. It cannot show which bytes survived compilation.

The 25 regular files with direct entries in the inventory reached 193 imported libraries and [two legacy wrappers](https://android.googlesource.com/platform/prebuilts/sdk/+/a4fe57362cba2d33571a7ade0d96d84ba6d5f6b7/current/androidx-legacy/Android.bp#13). Of those libraries, 192 declare Apache-2.0 and one declares BSD-3-Clause. Across all 73 paths, 203 libraries have Maven declarations. The archives contained 159 copies of the same Apache text, a JetBrains notice and a shortened Protobuf licence.

#### Credits inside installed apps

Four apps in the signed image define classes under `androidx.datastore.preferences.protobuf`. Managed Provisioning has 126, Private Space 80, Settings 128 and System UI 80. All four contain the 1,434-byte text from [DataStore 1.3.0-alpha11](https://android.googlesource.com/platform/prebuilts/sdk/+/a4fe57362cba2d33571a7ade0d96d84ba6d5f6b7/current/androidx/m2repository/androidx/datastore/datastore-preferences-external-protobuf/1.3.0-alpha11/). This text omits the copyright line and the paragraph about generated code.

[DataStore relocates](https://android.googlesource.com/platform/frameworks/support/+/8329e1710673387e10337b78081156f49378de9b/datastore/datastore-preferences-external-protobuf/build.gradle#33) Protobuf Java Lite 4.33.5. All 539 class files in its library matched after relocation. The [full licence](../ThirdParty/Android/Protobuf/LICENSE) matches both the [AndroidX prebuilt](https://android.googlesource.com/platform/prebuilts/androidx/external/+/2af7753093ea53bd5add598cb275c32c1b489d3a/com/google/protobuf/LICENSE) and [Protobuf v33.5](https://github.com/protocolbuffers/protobuf/blob/b6f9284da830b69be787732ffdaa35049d20a088/LICENSE). Preserve it with the [notices](../ThirdParty/Android/Protobuf/NOTICE) and [Apache licence](../ThirdParty/Android/Protobuf/LICENSE-APACHE) for Guava code in [Utf8](https://github.com/protocolbuffers/protobuf/blob/b6f9284da830b69be787732ffdaa35049d20a088/java/core/src/main/java/com/google/protobuf/Utf8.java#L199) and [ByteString](https://github.com/protocolbuffers/protobuf/blob/b6f9284da830b69be787732ffdaa35049d20a088/java/core/src/main/java/com/google/protobuf/ByteString.java#L235). Include these files with the image documentation. The Mac packager does not add them.

The [supplemental notice export](../Android/Image/release/README.md#collect-supplemental-notices) collects these files, the libfuse, kernel, bootloader and Terminal notices, the guest service licence and the signed image's WebView credits for review. Its manifest records the image identity and each file's digest. Only the WebView credits come from the supplied image. Check the other files against the final build and keep the original notices. Source and relinking requirements still apply.

All 51 installed apps whose build paths reached `androidx.concurrent:concurrent-futures:1.4.0-alpha01` retained its exact JetBrains notice for `kotlinx.coroutines`. The one other app on those paths was absent. Preserve the embedded notices.

#### Archives without a licence file

The search found no obvious licence filename in 54 archives. Their manifests or sources carry Apache-2.0 notices. A Maven version alone can identify the wrong binary.

| Archives | What we could verify |
| --- | --- |
| 31 Support Library and 6 Architecture Components | [Support import P6053362](https://android.googlesource.com/platform/prebuilts/sdk/+/c5e06510af5563d9881cdce65692cb57bf1795f5) and [Architecture import 4737625](https://android.googlesource.com/platform/prebuilts/sdk/+/968b6fccebc05e6091a9279c8e9432c4386d022d). CoordinatorLayout and Lifecycle Runtime differ from the imports only in ProGuard rules. [Jetifier assigned an incorrect version](https://android.googlesource.com/platform/frameworks/support/+/c13bc8c00ac92670855af30120b40d6be6b2722c) to the Architecture libraries. Exact source revisions remain open. |
| 14 AndroidX | The matching source archives contain 161 handwritten files and 11,385 generated Kotlin files. The [icon vectors](https://android.googlesource.com/platform/frameworks/support/+/585856c4f35f12b93a8ce64f4eedd1d0adedf32e/compose/material/material/icons/generator/raw-icons/LICENSE.txt) also carry Apache-2.0. Some binaries, including Slice, differ from Google Maven. |
| Design, Flexbox and Material | Design 28.0.0 differs from Google Maven in [ProGuard rules](https://android.googlesource.com/platform/prebuilts/sdk/+/dd4c37563794e569bd1f26f4d41a664dc030f123). Flexbox 0.3.2 matches its [AOSP import](https://android.googlesource.com/platform/prebuilts/sdk/+/eff70dd1e6d32d1ae8f6bb3a37a379f5f6bfa70d). All 453 Material Java sources match [a later revision](https://github.com/material-components/material-components-android/tree/ac7e18efeefb331850c561faf9ab8bf81d27ba68/lib/java) than the 1.14.0 tag. |

The [Window build rules](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/libs/WindowManager/Jetpack/Android.bp#24) also use a [separate Sidecar archive](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/libs/WindowManager/Jetpack/lib/window-sidecar-release.aar). It matches the [2021 import](https://android.googlesource.com/platform/frameworks/base/+/7dc16384dac034ea9291d3233362b116fe975cdd). Its manifest and the [corresponding Java sources](https://android.googlesource.com/platform/frameworks/support/+/93316e6e7208b2122812d5d3aa32529ee4a5f37c/window/window-sidecar/src/main/java/androidx/window/sidecar/) carry Apache-2.0 notices. The exact AndroidX build revision remains unconfirmed.

### System fonts

The signed test image and the target files for build 17174557 had the same
206 regular files in `/system/fonts`. All bytes matched. The two remaining
names, `DroidSans.ttf` and `DroidSans-Bold.ttf`, both link to `Roboto-Regular.ttf`.

| Files | Licence evidence |
| --- | --- |
| 201 | The system index includes the SIL Open Font License 1.1. The embedded licence fields agree wherever present. The two Noto Color Emoji files and Noto Sans Hanifi Rohingya have no embedded licence field. Keep the Unicode notice for the emoji files too. |
| 1 | `Roboto-Regular.ttf` matches [Roboto 3.015](https://android.googlesource.com/platform/external/roboto-fonts/+/eae1f30075e6817d7ac9d90122ceeb5aa4c10bcf/font/3.015/). Its metadata and [upstream licence](https://github.com/googlefonts/roboto-classic/blob/91d5d3e5b81efa04a77925cc609fdcdd7ee663d1/OFL.txt) specify the SIL Open Font License 1.1. |
| 4 | [AndroidClock and DroidSansMono](https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/data/fonts/), [Coming Soon](https://android.googlesource.com/platform/external/gf-fonts/+/82b08364c0b169529bd242d47f56882e41881ecf/comingsoon/Android.bp#30) and [Roboto Static 2.138](https://android.googlesource.com/platform/external/roboto-fonts/+/eae1f30075e6817d7ac9d90122ceeb5aa4c10bcf/RobotoStatic-Regular.ttf) match the pinned files. Their metadata and the system index agree on Apache 2.0. |

The [Roboto build rule](https://android.googlesource.com/platform/external/roboto-fonts/+/eae1f30075e6817d7ac9d90122ceeb5aa4c10bcf/Android.bp#22)
lists both licences but supplies only the Apache text. Keep the
[Roboto licence](../ThirdParty/Android/Fonts/Roboto-OFL.txt) with the
[font credits](../ThirdParty/Android/Fonts/NOTICE) and the original Android
notices. The credits preserve the copyright statements from all 214 font
faces, including the five faces in each of the two CJK collections.
Some statements differ from the ones in the index.

Keep the OFL fonts under the OFL when bundling them with the image. Check
reserved font names before modifying them. The same licence text also
appears against two HarfBuzz libraries. The [build rules](https://android.googlesource.com/platform/external/harfbuzz_ng/+/55c7a2d0c620a1f7dfdbc68be827547d870a0837/Android.bp#61)
apply project notices broadly and put the [two OFL test fonts](https://android.googlesource.com/platform/external/harfbuzz_ng/+/55c7a2d0c620a1f7dfdbc68be827547d870a0837/Android.bp#388)
in an unused file group. Exclude those two references from the font count.

The MPL, EPL and CDDL entries elsewhere in the image need a separate review.

## Optional microG image

The variant in `Android/Image/microg` adds the genuine microG packages to the image and changes how Android reports microG's certificate. The owner has not decided whether it is ever distributed. Its guide says never to distribute the output of its repacker, which uses public test keys.

Distributing the variant would add these to what the default image already asks.

- The licence text and notices for two Apache-2.0 apps, microG Services and Companion.
- Attribution for artwork under CC-BY-4.0 and CC-BY-SA-4.0.
- Notices and possibly more for the native libraries inside GmsCore. Their licences are not established, so we cannot say what they ask.
- A marked change to AOSP's framework and device configuration.

| Component | Upstream | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| microG Services and Companion | [microg/GmsCore](https://github.com/microg/GmsCore/tree/998388eba3cc2e09deae4a5387c962e3fc6770e4) | v0.3.19.252432, hashes in `repack.ini` | Apache-2.0 | APKs unchanged. ARM64 libraries are also copied out of GmsCore. | Text, Notice |
| microG artwork | Same | Same | CC-BY-4.0 and CC-BY-SA-4.0 on some source files | None | Attribution. CC-BY-SA also asks adaptations to use the same licence. |
| Native libraries inside GmsCore: libc++, Conscrypt, Cronet, Mapbox GL, OpenCV and an image processing library | Several | Bundled in the APK | **Not established**. The APK holds no texts for them. | None | **Not established** |
| Signature reporting change | [LineageOS](https://github.com/LineageOS/android_frameworks_base/commit/198fa72864710315a791ca620ffb2f6c823b6054) and AOSP `frameworks/base` | `198fa728` | Apache-2.0 | Ported to Android 17. The repacker redirects one call in `services.jar`. | Text, Notice, Mark |
| Device configuration patch | AOSP `device/google/cuttlefish` | `2258630a0f68` | Apache-2.0 | `cuttlefish-microg.patch` | Text, Notice, Mark |

The smali library that the repacker uses is not placed in the image.

## Tools we use and do not ship

| Tool | Where it comes from | Licence | What it is for |
| --- | --- | --- | --- |
| Swift 6.4.4 toolchain for Linux | swift.org, installed by `Tools/linux-swift.sh` | [Apache-2.0 with a Runtime Library Exception](https://github.com/swiftlang/swift/blob/swift-6.4.4-RELEASE/LICENSE.txt) | Checks Swift code on Linux. Nothing we ship is built with it. |
| Probe app | This repository, `Tests/Probe` | Apache-2.0 | A test tool that reports what a guest supports. It is never part of a release. The Android guest workflow saves a build of it as an artifact. |

The toolchains that the repacker and composer build download also stay on the build machine. The parts of them that end up in the composer are in [its table](#code-in-the-patched-composer).

## Downloaded at the person's request and not distributed by us

| Component | Upstream | Version or pin | Licence | Our changes | Distributor must |
| --- | --- | --- | --- | --- | --- |
| F-Droid app. **Not distributed by us.** | [f-droid.org](https://f-droid.org/F-Droid.apk), source at [fdroid/fdroidclient](https://gitlab.com/fdroid/fdroidclient) | Version code 2000053 or later, signer pinned in [AppSource.swift](../Shared/PlayerCore/AppSource.swift) | **GPL-3.0** or later | None | Nothing from us while we do not ship it |

The developer script [fetch.py](../Tests/Compatibility/fetch.py) also downloads open-source apps for [compatibility runs](../Tests/Compatibility/README.md). None of them ships with Emulatte.

## Not established

- Which Rust version the first release will use. Each build records its compiler in `Engine/rust/rustc.txt` alongside the standard library notices.
- Whether the composer notices cover code with no source line number and files that supply only macros.
- The applicable libfuse texts, notices and replacement procedure in MediaProvider, and which other files in APEX modules hold LGPL code.
- Which terms permit distribution of the nine UprobeStats objects, and how to meet the terms for the statically linked elfutils code in each binary.
- Whether we can distribute U-Boot with `libxbc`, and which additional file-level notices apply to the kernel, its modules and U-Boot.
- WebView's full third-party list.
- Source and terms for Microdroid's static dependencies, prebuilt runtimes and files outside the ELF inventory.
- Whether the Android SDK agreement or Google's CI build terms limit redistribution.
- Which compilation order Android used for the Wi-Fi driver and whether our expanded virtual-device configuration matches Android's build. Several orders produce identical bytes.
- Native library licences in the microG variant.

## Open decisions

1. **Where to host source.** Next to the image download, or behind a written offer. Someone has to keep it available.
2. **The virtualisation module.** Keep full AVF by default. Compare the [reduced build](../Android/Image/reduced-virt.md) on fresh data before considering a switch. Verify boot, app search, package changes and upgrade safety. Account for both nested kernels and U-Boot until the final inventory shows they are absent.
3. **WebView.** Ship Google's prebuilt APK or build it from Chromium source, which would also give a third-party list.
4. **Google's build or our own.** Redistributing the CI build depends on its terms and on the SDK agreement question.
5. **Avo's BSD text.** Ask Avo to add the licence file and an engine copyright line.
6. **Image notices.** Decide how to add the missing kernel, WebView and Emulatte entries, and where people read them.
7. **Rust toolchain.** Pin it for releases, so the notices match the binary.
8. **microG.** Decide whether that variant is ever distributed.
9. **Legal review** before the first release.
