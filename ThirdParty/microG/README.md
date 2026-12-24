# microG Services and Companion

The optional Android image uses [microG GmsCore v0.3.19.252432](https://github.com/microg/GmsCore/tree/998388eba3cc2e09deae4a5387c962e3fc6770e4), copyright 2013-2025 microG Project Team. The project uses the [Apache License 2.0](../../LICENSE). The [release](https://github.com/microg/GmsCore/releases/tag/v0.3.19.252432) contains both apps. This repository contains neither APK.

[The fetch script](../../Android/Image/microg/fetch.sh) keeps the APKs intact and extracts copies of the ARM64 libraries from GmsCore. Retain the notices for the bundled libraries and [artwork](https://github.com/microg/GmsCore/tree/998388eba3cc2e09deae4a5387c962e3fc6770e4/LICENSES) when distributing an image.

[The Cuttlefish change](../../Android/Image/microg/cuttlefish-microg.patch) applies to the player's patched [device configuration](https://android.googlesource.com/device/google/cuttlefish/+/2258630a0f683a875b0d84c387e9c4cddd69c406/shared/device.mk). Copyright The Android Open Source Project, Apache License 2.0. Emulatte contributors extended the product checks in 2026.
