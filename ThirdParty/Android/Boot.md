# Kernel and bootloader notices for Android 17

These files cover the kernel licence texts and selected driver notices for
[Android CI build 17174557](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/1).
Keep the original notices in the image. Before distribution, match the
binaries against the source, review the remaining file-level terms and
provide the corresponding source, configuration and build scripts.

## Three Linux kernels

| Payload | Pinned kernel source | GPL version 2 text |
| --- | --- | --- |
| Android `boot.img` | [7db742ad9d16](https://android.googlesource.com/kernel/common/+/7db742ad9d16a7d148b90d8d776f0dcf046bd2c0/) | [Main kernel](Kernel/LICENSES/preferred/GPL-2.0) |
| `etc/fs/microdroid_kernel` in `com.android.virt.apex` | [6302a0abb9ea](https://android.googlesource.com/kernel/common/+/6302a0abb9ea64263f0297145ba7c13819e4313e/) | [Microdroid](Kernel/Microdroid/GPL-2.0) |
| `system/etc/microdroid_crashdump_kernel` inside `etc/fs/microdroid.img` | [9d9c7472ef9e](https://android.googlesource.com/kernel/common/+/9d9c7472ef9e4400d2d360e19df0fade98591607/) | [Microdroid](Kernel/Microdroid/GPL-2.0) |

All three revisions have identical [COPYING](Kernel/COPYING) and
[Linux system call exception](Kernel/LICENSES/exceptions/Linux-syscall-note)
files. The two Microdroid kernels share the same
`LICENSES/preferred/GPL-2.0`. The main kernel uses a different Free
Software Foundation contact address. We kept both files verbatim.

## External modules

The [kernel build manifest](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/1/raw/manifest_16041044.xml)
pins two other projects for five modules. [Driver notices](Kernel/NOTICE)
reproduce the licence and copyright headers from the four virtual-device
drivers and group the identical notices from seven virtio-media files.

- [Virtual-device build rules](https://android.googlesource.com/kernel/common-modules/virtual-device/+/138b39b97781f34fe3cbfccad59e32a7dd0d3a5f/BUILD.bazel#387)
  select `goldfish_address_space.ko`, `goldfish_pipe.ko`,
  `goldfish_sync.ko` and `v4l2loopback.ko`. The first two source files
  specify GPLv2. The other two allow GPLv2 or later. The loopback header
  includes the Linux system call exception. The shared `defconfig_test.h`
  and `v4l2loopback_formats.h` carry no separate licence header.
- [virtio-media.ko](https://android.googlesource.com/platform/external/virtio-media/+/c8d880c2ac0aa5bbf309cf64d61d3852f99e2b25/driver/BUILD.bazel#19)
  reports `Dual BSD/GPL`. Its three C files and four headers offer
  BSD-3-Clause or GPL-2.0+. The [project licence](Kernel/virtio-media/LICENSE)
  assigns GPLv2 to the driver directory. Retain the driver source and
  both texts. Check the terms before relying on the BSD option.

## U-Boot

The full virtualisation module includes `etc/u-boot.bin` from
[U-Boot 9d63f7b17f69](https://android.googlesource.com/platform/external/u-boot/+/9d63f7b17f6915f6fccf9f7941df675449466b27/).
The [project licence](U-Boot/LICENSE) names Wolfgang Denk and the other
contributors. The [licence guide](U-Boot/Licenses/README) explains which
terms to check in individual files. Keep the [GPLv2 text](U-Boot/Licenses/gpl-2.0.txt)
and [standalone application exception](U-Boot/Licenses/Exceptions) with
those notices.

### Boot configuration needs a licence review

The [Cuttlefish prebuilt](https://android.googlesource.com/device/google/cuttlefish_prebuilts/+/20b21be88b5631b7fc8d76c64bfa4c1a068ef0e9/bootloader/Android.bp#20)
specifies GPL-2.0-only. Its [symbol map](https://android.googlesource.com/device/google/cuttlefish_prebuilts/+/20b21be88b5631b7fc8d76c64bfa4c1a068ef0e9/bootloader/crosvm_aarch64/System.map#1987)
matches [build 16106771](https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/1/raw/System.map)
and lists `addBootConfigParameters` and `addBootConfigTrailer`.
The [Cuttlefish configuration](https://android.googlesource.com/platform/external/u-boot/+/9d63f7b17f6915f6fccf9f7941df675449466b27/cuttlefish.fragment#54)
enables `CONFIG_XBC`. [U-Boot links to the source](https://android.googlesource.com/platform/external/u-boot/+/9d63f7b17f6915f6fccf9f7941df675449466b27/lib/libxbc/libxbc.c)
in [Android's bootloader library](https://android.googlesource.com/platform/bootable/libbootloader/+/e51122a59fb87ff25079cfd0980b49a6b4f78649/libxbc/libxbc.c),
which uses [Apache 2.0](U-Boot/libxbc/COPYING).

Resolve the [Apache 2.0 and GPLv2 compatibility question](https://www.apache.org/licenses/GPL-compatibility.html)
before distributing this binary. The standalone exception concerns
applications that call U-Boot through its jump table. The build compiles
`libxbc` into U-Boot. Including both licences does not resolve that issue.

### Other components

The [notices](U-Boot/NOTICE) group matching attributions by source file
and preserve the separate terms for the sparse image writer, EFI code,
regular expressions, DNS and compression. They cover selected components
identified from the map, source headers and build rules.

- Android boot, fastboot, EFI, virtio and Verified Boot use the
  [BSD two-clause](U-Boot/Licenses/bsd-2-clause.txt),
  [BSD three-clause](U-Boot/Licenses/bsd-3-clause.txt) and
  [MIT](U-Boot/Licenses/mit.txt) texts. U-Boot's MIT file credits EPAM
  Systems. The notices preserve the Android and Chromium credits.
- The [hash table](https://android.googlesource.com/platform/external/u-boot/+/9d63f7b17f6915f6fccf9f7941df675449466b27/lib/hashtable.c#1)
  specifies [LGPL 2.1](U-Boot/Licenses/lgpl-2.1.txt) or later. Review
  the GPL conversion or relinking terms for the combination.
- The [device tree library](https://android.googlesource.com/platform/external/dtc/+/6ab7e35a241f6b1513c4701c66fe479ab040eafb/libfdt/fdt.c#1)
  offers GPLv2 or later or BSD two-clause terms. U-Boot imports it from
  a separate project.

Use the [bootloader build manifest](https://ci.android.com/builds/submitted/16106771/u-boot_crosvm_aarch64/1/raw/manifest_16106771.xml)
for the external sources and the [ARM64 build rules](https://android.googlesource.com/platform/external/u-boot/+/9d63f7b17f6915f6fccf9f7941df675449466b27/BUILD.bazel#15)
for the configuration fragments. Check the final link inputs and embedded
programs before deciding which other notices apply.
