#!/usr/bin/env bash
# Run once from the AOSP root, after copying the player overlay.
set -euo pipefail

dir=vendor/emulatte/Image/microg
if [[ ! -f build/soong/soong_ui.bash || ! -f $dir/Android.bp.in ]]; then
    echo 'Run from the AOSP root with the player overlay installed.' >&2
    exit 1
fi
if [[ -e $dir/prebuilts || -L $dir/prebuilts ]]; then
    echo "Refusing to replace $dir/prebuilts" >&2
    exit 1
fi

release=https://github.com/microg/GmsCore/releases/download/v0.3.19.252432
signer=9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165
stage=$(mktemp -d "$dir/.fetch.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

fetch() {
    local asset=$1 apk=$stage/$2 digest=$3 report
    curl --proto '=https' --fail --location --show-error --silent \
        --output "$apk" "$release/$asset"
    printf '%s  %s\n' "$digest" "$apk" | sha256sum --check
    report=$(apksigner verify --print-certs "$apk")
    # Newer apksigner versions name the signature scheme before "Signer". Accept one signer only.
    if [[ $(sed -n 's/^.*certificate SHA-256 digest: //p' <<< "$report") != "$signer" ]]; then
        echo "Unexpected signing certificate for $asset" >&2
        exit 1
    fi
}

fetch com.google.android.gms-252432038.apk GmsCore.apk \
    9538d04e2a9dec0d4bc6bf1fdc6f10fa1d538633b5c2bef828f4225ab3fe2390
fetch com.android.vending-85222538.apk Companion.apk \
    8d4cd000ea32321e6a26f5aa81781d38f9a245420a46061122564b7d284fc82e

unzip -qj "$stage/GmsCore.apk" 'lib/arm64-v8a/*.so' -d "$stage/arm64-v8a"
cp "$dir/Android.bp.in" "$stage/Android.bp"
mv -T "$stage" "$dir/prebuilts"
trap - EXIT
