# Checking a build before booting it

`verify-images.sh` checks the image folder on the build host or Mac. It reads files in place and needs Bash 3.2+ and Python 3.8+.

**These are metadata checks only. The script doesn't verify signatures, establish authenticity or prove the image boots.**

```sh
Android/Image/verify-images.sh IMAGE_DIR [TARGET_FILES_ZIP]
```

`IMAGE_DIR` is the unzipped `aosp_player_cf_arm64-img-*.zip`. `TARGET_FILES_ZIP` is `aosp_player_cf_arm64-target_files-*.zip` from the same build.

```sh
mkdir player-images
unzip out/dist/aosp_player_cf_arm64-img-*.zip -d player-images
vendor/emulatte/Image/verify-images.sh player-images \
  out/dist/aosp_player_cf_arm64-target_files-*.zip
```

| Exit | Meaning |
| --- | --- |
| 0 | No `FAIL`. Read the `WARN` and `GAP` lines. |
| 1 | At least one `FAIL`. |
| 2 | Wrong arguments, or no suitable `python3`. |

`WARN` is something unexpected that may still work. `GAP` is something the script didn't check.

## Image folder

All nine images in `RuntimeConfiguration.swift` must be nonempty regular files. The app rejects symlinks. Only `super`, `userdata` and `vbmeta` may be sparse. The script checks for liblp geometry and reports the userdata filesystem.

The boot images must have v3 or v4 headers. The script checks section sizes, the uncompressed arm64 kernel and the generic and vendor ramdisks. A v4 vendor ramdisk table must cover the ramdisk without gaps or overlaps and leave data for normal boot after the engine skips recovery fragments.

## vbmeta

The script checks AVB footer ranges and descriptor lengths. Android accepts up to 64 KiB of vbmeta per image, excluding partition padding. The player requires zero header flags. Android also rejects nonzero flags in chained vbmeta.

`vbmeta.img` must chain `boot`, `init_boot`, `vbmeta_system`, `vbmeta_system_dlkm` and `vbmeta_vendor_dlkm`. The engine follows one level. Duplicate, nested and unsupported chains fail.

`vendor_boot.img` is required. The pinned Make and Soong rules include its descriptors directly in `vbmeta.img`. The script also accepts a `vendor_boot` chain if the image has vbmeta in an AVB footer.

A chain to `pvmfw` fails because the guest disk lacks that partition. Keep `PRODUCT_BUILD_PVMFW_IMAGE := false`.

If available, `avbtool info_image` cross-checks the chain. The script looks in `AVBTOOL`, `PATH`, `ANDROID_HOST_OUT` and `ANDROID_BUILD_TOP`, in that order. `AVBTOOL` may point to `avbtool.py`.

## Optional target_files archive

The script rejects duplicate entry names in the target-files ZIP and in the guest service APK. It compares regular images other than `super.img` with `IMAGES/` byte for byte. Missing archive entries produce warnings. If a required file is missing or a symlink, the script checks the remaining images and withholds the match result.

It checks the partition trees for the player `user` build, `ro.debuggable=0`, insecure adb settings, debug ramdisk files, the guest service, arm64 JNI library, privileged permissions, SELinux policy sources and touchscreen map.

It doesn't inspect the partitions inside `super.img`, the compiled SELinux policy, the framework display overlay or the APK signer.

## Sources

Checked against AOSP `android-17.0.0_r2` (`bootimg.h`, `avbtool.py`, `libfs_avb`), Cuttlefish `2258630a` (`shared/BoardConfig.mk`), Soong `dd2b84ae` (`fsgen/vbmeta_partitions.go`) and `avo-vmm` `8758854f` (`android.rs`, `cuttlefish.rs`). Tests used synthetic images. A real player build remains untested.
