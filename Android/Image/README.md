# Player image

An overlay on AOSP's ARM64 Cuttlefish phone that adds `PlayerGuestService`, built as a `user` image.

**Status: not built and not booted.** The names, paths and behaviour below come from reading the sources at the pinned tag on 24 December 2026.

## Target

| | |
| --- | --- |
| AOSP tag | `android-17.0.0_r2`, Android 17 QPR2 |
| Build ID | `CP4A.261205.010`, security patch 2026-12-05 |
| Lunch | `aosp_player_cf_arm64-cp4a-user` |
| Base product | `aosp_cf_arm64_only_phone` |
| Product and device | `aosp_player_cf_arm64`, `player_arm64` |

`cp4a` is what `aosp_current` points to at this tag. The tag resolves to these commits:

| Repository | Commit |
| --- | --- |
| `platform/manifest` | `8946a827cad2f74782fc4aa96ce9196e56a40d15` |
| `platform/build` | `db2af4273fbe327f4d082f92e42193fbbedc3d1b` |
| `platform/build/release` | `1dd4bb079b8d31788dded6bb16758b868944e225` |
| `platform/build/soong` | `dd2b84ae971545ef09410d658e19cc83722e4c9a` |
| `device/google/cuttlefish` | `2258630a0f683a875b0d84c387e9c4cddd69c406` |

References: [build numbers](https://source.android.com/docs/setup/reference/build-numbers), [requirements](https://source.android.com/docs/setup/start/requirements), [download](https://source.android.com/docs/setup/download), [building](https://source.android.com/docs/setup/build/building), [Cuttlefish](https://source.android.com/docs/devices/cuttlefish/get-started), [release signing](https://source.android.com/docs/core/ota/sign_builds).

## Build host

A 64-bit x86 Linux machine. AOSP documents 400 GB of free disk, 250 GB for the checkout and 150 GB for the build, and at least 64 GB of RAM. Install the packages listed on the requirements page and the `repo` launcher. A system JDK is not needed.

```sh
./preflight.sh ~/aosp17
```

Exit 0 means nothing outright blocks a build. It can still print warnings that the disk or RAM is far too small.

## Sync

```sh
mkdir -p ~/aosp17 && cd ~/aosp17
repo init --partial-clone --no-use-superproject \
  -b refs/tags/android-17.0.0_r2 \
  -u https://android.googlesource.com/platform/manifest
repo sync -c -j"$(nproc)"
git -C .repo/manifests rev-parse HEAD   # must print the manifest commit above
```

A branch has the same name as the tag, so keep the `refs/tags/` prefix.

## Integrate

The two directories in this repository's `Android/` map to `vendor/androidplayer/`:

| Here | In the AOSP tree |
| --- | --- |
| `Android/Image` | `vendor/androidplayer/Image` |
| `Android/GuestService` | `vendor/androidplayer/GuestService` |

Copy them into a tree that has no `vendor/androidplayer` yet. `PLAYER` is your checkout of this repository.

```sh
mkdir vendor/androidplayer
cp -R "$PLAYER/Android/Image" "$PLAYER/Android/GuestService" vendor/androidplayer/
git -C "$PLAYER" rev-parse HEAD         # record with the build
git -C "$PLAYER" status --short         # should print nothing
```

The overlay already adds the service and its SELinux directory, from `aosp_player_cf_arm64.mk` and `player_arm64/BoardConfig.mk`. Don't add the two lines from the GuestService README a second time.

## Build

In bash, from the top of the AOSP tree:

```sh
source build/envsetup.sh
lunch aosp_player_cf_arm64-cp4a-user
m dist
repo manifest -r -o out/dist/manifest-pinned.xml
```

Check that `lunch` reports `TARGET_BUILD_VARIANT=user`. No `-j` is given, so Soong picks its own parallelism from the CPU count and RAM.

Expected outputs, not yet confirmed by a build:

| Path | Contents |
| --- | --- |
| `out/target/product/player_arm64/` | partition images |
| `out/dist/aosp_player_cf_arm64-img-*.zip` | image set |
| `out/dist/aosp_player_cf_arm64-target_files-*.zip` | input to release signing |
| `out/dist/cvd-host_package.tar.gz` | Cuttlefish host tools for smoke tests |

The host tools are not part of the Mac app. An x86_64 build host may only produce x86_64 tools, and booting an ARM64 image with acceleration needs an ARM64 host with KVM.

## Check a booted image

```sh
adb shell getprop ro.build.type      # user
adb shell getenforce                 # Enforcing
adb shell pm path org.local.androidplayer.guest
```

PackageManager and `pm` come with the base system. A `user` build's `init` ignores `androidboot.selinux=permissive`.

## Before shipping

**adb is open.** Cuttlefish's `shared/device.mk` sets `ro.adb.secure=0` on `user` builds, so `adbd` accepts connections without authorization. This overlay does not change it. Changing it needs a patch to Cuttlefish.

**Keys are public.** A plain build uses AOSP's test keys. Anyone can sign an APK with the test platform key and get platform permissions.

**The base contacts Google.** Cuttlefish sets `remote_provisioning.hostname` to a Google preproduction server. This overlay adds no SDK, GMS or other Google service, but the inherited base has not been audited for them.

**Booting outside `launch_cvd` is untested.** `launch_cvd` supplies boot configuration and host-side services, including KeyMint and Gatekeeper by default. Another virtual machine monitor has to provide them or select the guest implementations, which Cuttlefish itself labels insecure.

## Release signing

Start from the `target_files` zip. Make the keys with `development/tools/make_key`, and run `m otatools` if the signing script is missing. The command covers APK and OTA certificates only:

```sh
S=build/make/target/product/security
out/host/linux-x86/bin/sign_target_files_apks -o -d "$KEYS" \
  --key_mapping "$S/bluetooth=$KEYS/bluetooth" \
  --key_mapping "$S/nfc=$KEYS/nfc" \
  out/dist/aosp_player_cf_arm64-target_files-*.zip signed-target_files.zip
```

`$KEYS` holds `releasekey`, `platform`, `shared`, `media`, `networkstack`, `sdk_sandbox`, `bluetooth` and `nfc`. APEX container and payload keys and AVB keys also need replacing, and that is not worked out here. Cuttlefish signs AVB with `external/avb/test/data/testkey_rsa4096.pem`. Don't call an image release-signed until both are done. Keep private keys out of this repository and back them up.

## Keeping user data

- Choose release keys before anyone stores data. Changing the platform or app keys under existing `/data` can force a wipe.
- An image update must not overwrite `userdata`, `metadata` or `misc`. `/data` is encrypted with a key directory on `/metadata`, so back the two up together.
- KeyMint state belongs with them. In a default Cuttlefish run it lives on the host, outside the disk images. Switching KeyMint implementations on an existing `/data` should be expected to lose access to it.
- Don't move an existing install to an older security patch level or release.
- Test an upgrade on a copy of real data first.
