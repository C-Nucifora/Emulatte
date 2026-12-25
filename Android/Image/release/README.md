# Re-sign a CI build for release

This tool turns Google's published `userdebug` build into a player image signed only with our keys. It needs no AOSP checkout. It edits the target-files archive first and signs once, the way device makers do.

No image from this tool has booted yet. Finish the [checks on a Mac](#check-on-a-mac) before you publish one. The engine also has to [verify the image](#verified-boot), which it does not do today.

Google publishes no `user` build of this target. The tool turns debugging off by property, removes debug files and takes `su` out of permissive mode. [Some debug behaviour is compiled in](#what-stays-different-from-a-source-build) and stays.

## Make the keys once

Each published key gets its own replacement. That is 60 certificates, 42 APEX payload keys and one AVB key.

```sh
Android/Image/release/keys.py /path/to/private/keys
```

The folder must be outside the repository, with mode 0700 and files at 0600. The tool refuses anything else. It passes key paths to the signing tools and never reads or prints a private key. Keys made here have no passphrase, so protect the disk. Keep an offline backup. If you lose a key, installed copies cannot take an update signed with a new one without losing their data.

Never use the same keys for tests and releases. Delete test keys when you finish.

## Build

Use the machine and packages from the [repacker's guide](../remix/README.md#build-on-linux), plus grep. Allow 40 GB free.

```sh
Android/Image/release/release.py "$HOME/emulatte-release" \
  --keys /path/to/private/keys --version 1
```

Raise `--version` for every release. It ends up in the build fingerprint, which Android compares to notice an update.

A release carries the composer of the development image. The tool runs [the repacker's composer build](../composer/README.md) with the patches that [payload.json](../remix/payload.json) names, [our resize patch](../goldfish-hwc3.patch) today. The pins, the control builds, the check of a cached build and [the expected result](../composer/README.md#the-expected-result) are the repacker's. The tool then signs the APEX again with our keys, like every other APEX. The first run downloads about 2.7 GB more into `cache/composer` below the work directory and takes about seven minutes longer.

Two options choose another composer. `--composer FILE` installs an APEX you built elsewhere and builds nothing. Nothing here checks how that file was made. `--stock-composer` keeps Google's composer, which cannot resize a display. The first lines of output say which composer the release gets.

`ro.emulatte.composer_sha256` holds the hash of the composer APEX before our signature, or `stock`. A development image from the same checkout reports the same value, and the signed file in the image hashes to another. The revision ends in `-dirty` if [the composer's pins](../composer/README.md#the-expected-result) do not list FILE, because the commit then does not lead back to its source.

The result is a `player-*` folder with the nine images, a `.signers.json` list and `sign.log`. The log names key files and holds no key contents. The signed target-files archive also records key paths, so the tool deletes it.

## What it does

1. Checks every input against [the repacker's pins](../remix/inputs.ini).
2. Builds the composer from its own pinned sources, unless an option chose another one.
3. Installs [the repacker's payload](../remix/payload.json) into the target files. The guest service, overlays, properties, allowlist, SELinux rules and composer are the ones in the development image.
4. Sets the properties a `user` build sets, names the product `aosp_player_cf_arm64` and the device `player_arm64`, and drops the files in [removed.txt](removed.txt).
5. Makes the `su` domain enforcing, compiles the policy with its neverallow checks and installs the result as the precompiled policy. Init then has no reason to compile it at boot.
6. Signs with `sign_target_files_apks` and a mapping for every key in [keys.txt](keys.txt).
7. Builds the images with `img_from_target_files` and adds the stock empty `userdata.img`.
8. Unpacks the finished images and stops if a check fails.

The checks cover AVB hashes, signatures and chains with our key, [verify-images.sh](../verify-images.md) against the signed archive, the signer of every APK and APEX including nested APKs, the policy, the removed files and a search for published test keys. Signing changes the composer APEX, so the tool unpacks the signed one and compares every file in it with the APEX that went in.

## Traps in the standard signing flow

The [AOSP guide](https://source.android.com/docs/core/ota/sign_builds) suggests `-d` with a key folder. On this build that is not enough.

- `-d` leaves APEX containers, APEX payloads, NFC and Bluetooth on published keys. The run then stops at the ART APEX, because `otatools.zip` lacks that test key. The error blames ML-DSA support.
- The signer has no option for `vbmeta_system_dlkm` and `vbmeta_vendor_dlkm`. It leaves them on the AVB test key and reports success. The tool puts our key in `misc_info.txt` first.
- It accepts `--avb_system_other_key` and then leaves `system_other` unsigned, because the stock `misc_info.txt` has no entry to update. The tool adds one.
- It replaces certificates in `mac_permissions.xml` only if it finds the published ones by relative path. Otherwise it skips them without an error. Run it from the unpacked `otatools`.
- It skips APEXes marked `PRESIGNED`. The CTS shim APEX is one, and the public test key signed the privileged app inside it. The tool removes it.
- APEXes that share a name need one payload key, or `apexd` installs none of them. That applies to the two composers, three KeyMint, two Gatekeeper and three camera APEXes.

## What stays different from a source build

| Gap | Effect |
| --- | --- |
| `init` and `fs_mgr` compiled for `userdebug` | `init` accepts permissive SELinux and a first-stage console if the boot configuration asks. Only the engine writes that. `init` also reads `/data/local.prop`. `fs_mgr` still allows writable overlays on system partitions once dm-verity is off, so the engine must keep `vbmeta` read-only. |
| `userdebug` SELinux rules | The platform policy keeps 354 debug-only allow rules that do not name `su`. The image has no permissive domain. |
| Debug variants inside APEXes, such as `adbd` | `adbd` allows root only while `ro.debuggable` is 1. |
| `system_other` in slot B | It holds compiled code for some system apps. Android copies that to the data partition on first boot without checking it. A source build has the same hole. The image is signed, so the engine can check it. |
| Display overlay | A separate static overlay APK sets the value. The source build changes the framework's own resource. |
| Kernel | The same Google build either way. |

An exact `user` platform policy is within reach. `system/sepolicy` at the pinned commit rebuilds Google's `userdebug` policy statement for statement, and the `user` variant links with the other partitions once their own debug rules go. It needs `checkpolicy` from the pinned `external/selinux`.

Three published keys still appear in two packages. Two sit in files for nested VMs. The third is a check in WebView, which connects to Samsung's stylus service if Samsung or the AOSP platform test key signed it. [audit.py](audit.py) lists them. Android does not accept any of them as a signer for this image.

## Verified boot

The images chain to `avb.pem`. The tool prints the SHA-256 of the public key. The engine must check it, because Android assumes its bootloader did.

Before loading the kernel, the engine must

1. check the `vbmeta.img` signature against a public key built into the engine or app, and require zero flags
2. check each chained vbmeta against the key in its chain descriptor
3. check `boot`, `init_boot` and `vendor_boot` against their hash descriptors, using the bytes it is about to run
4. check `system_other`, slot B of `super.img`, against the same key before the first boot
5. reject a rollback index below the highest one it has accepted, stored where the guest cannot write
6. attach `vbmeta` read-only
7. report `verifiedbootstate=green`, `vbmeta.device_state=locked` and `vbmeta.public_key_digest`

Android then refuses to boot when a vbmeta signature or digest is wrong, and dm-verity rejects changed blocks. A development engine must keep reporting orange and unlocked.

KeyMint ties its keys to the boot key and the locked state. An instance created unlocked cannot open its data once the engine reports locked. Start release instances fresh.

## Licences

Google built every binary in the image except our own APKs and the composer service. Redistribution still carries duties. Get legal advice before the first release.

- **Kernel, GPL-2.0.** `boot.img` and all 169 modules come from [kernel build 16041044](https://ci.android.com/builds/submitted/16041044/kernel_aarch64/latest), `kernel/common` at `7db742ad9d16a7d148b90d8d776f0dcf046bd2c0`. That build's `manifest_16041044.xml` pins the module sources and toolchain. The NOTICE files in the image do not mention the kernel or its modules, so the release must.
- **GPL and LGPL userspace.** Examples are iptables, iproute2, dnsmasq, e2fsprogs, f2fs-tools, exfatprogs, bpftool, sgdisk, libexif, libnl and v4l-utils. The [CI manifest](https://ci.android.com/builds/submitted/17174557/aosp_cf_arm64_only_phone-userdebug/latest) pins each project.
- **Source offer.** Links to Google's servers can disappear. Keep our own copy of both manifests and of the complete source for the copyleft projects, build scripts included, and offer that.
- **Notices.** Android keeps them in `etc/NOTICE.xml.gz` on each partition and shows them under Settings, About phone, Legal information. Put the same texts and the kernel's in the app or the download.
- **Our changes.** The guest service and overlays are Apache-2.0. The composer is Apache-2.0 with our patch marked as a change. Signing changes no licence. We alter no GPL code.

## Check on a Mac

Use a fresh instance each time.

1. Android boots to the home screen with the normal engine, and again after a restart.
2. `kernel.log` has no `Compiling SELinux policy` line, no AVB error and no APEX activation failure. That line means init rejected the precompiled policy.
3. The guest service answers the app. Open two apps, resize them, type and touch in both.
4. The composer, KeyMint, Gatekeeper and camera APEXes are active.
5. Fingerprint, `ro.build.type`, `ro.debuggable`, `ro.adb.secure` and `ro.emulatte.*` have the released values.
6. Nothing listens on port 5555 over TCP or vsock, and `adbd` is not running.
7. An APK signed with the public AOSP platform key installs as an ordinary app. It gets no signature permission and cannot join `android.uid.system`.
8. WebView, networking, sound, camera, clipboard, file sharing and clean shutdown work.
9. Version 2 with the same keys opens version 1's data, once the app can update an instance. Today it treats a new image as a new instance.
10. With a verifying engine, changing one byte of `boot.img`, `vbmeta.img` or a system file stops the boot.

Run the offline tests from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Android
```
