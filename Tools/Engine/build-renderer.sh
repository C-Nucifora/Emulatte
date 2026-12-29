#!/bin/bash
# Assemble an Apple silicon development renderer from pinned source archives.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
if [[ $(uname -sm) != 'Darwin arm64' ]]; then
    echo 'Use an Apple silicon Mac with full Xcode.' >&2
    exit 1
fi
tools=(cmake ninja xcodebuild xcrun shasum tar patch unzip lipo codesign strings nm)
if [[ -z ${RENDERER_ARCHIVES:-} ]]; then tools+=(curl); fi
for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
if ! xcodebuild -version >/dev/null || ! sdk=$(xcrun --sdk macosx --show-sdk-path) ||
    [[ ! -d "$sdk" ]]; then
    echo 'Select full Xcode with the macOS SDK before building the renderer.' >&2
    exit 1
fi
if [[ -n ${RENDERER_ARCHIVES:-} ]]; then
    RENDERER_ARCHIVES=$(cd "$RENDERER_ARCHIVES" && pwd)
fi
work=$(cd "${TMPDIR:-/tmp}" && mktemp -d "$PWD/player-renderer.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
out="$work/Renderer"

# No Git submodules or mutable branches. Verify even a local archive before use.
while read -r directory repo revision sha256; do
    archive="$work/$revision.tgz"
    if [[ -n "${RENDERER_ARCHIVES:-}" ]]; then
        cp "$RENDERER_ARCHIVES/$revision.tgz" "$archive"
    else
        curl -fsSL --proto '=https' "https://codeload.github.com/$repo/tar.gz/$revision" -o "$archive"
    fi
    printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c -
    mkdir -p "$directory"
    case "$directory" in
        avo)
            # Only the ASTC format fix and its notices. The app and AvoKit are not dependencies.
            tar -xzf "$archive" -C avo --strip-components 1 \
                "avo-$revision/scripts/gfxstream-patches/0002-hide-linear-astc-sampling.patch" \
                "avo-$revision/LICENSE" "avo-$revision/NOTICE"
            cmp avo/LICENSE "$root/ThirdParty/AvoEngine/LICENSE"
            cmp avo/NOTICE "$root/ThirdParty/AvoEngine/NOTICE"
            ;;
        *)
            if [[ "$directory" == mvk/External/* ]]; then
                reference="mvk/ExternalRevisions/${repo##*/}_repo_revision"
                [[ $(cat "$reference") == "$revision" ]] || { echo "Wrong pin for $repo" >&2; exit 1; }
            fi
            tar -xzf "$archive" -C "$directory" --strip-components 1
            if [[ "$directory" == mvk ]]; then mvk_revision="$revision"; fi
            ;;
    esac
    printf '%s/  %s@%s\n' "$directory" "$repo" "$revision" >> "$work/pins.txt"
done < "$root/Tools/Engine/renderer.sources"

# gfxstream gets the series in renderer-patches. Patch 0001 is Avo's fix as a
# mail, and must leave the tree as the pinned original leaves it.
series=("$root"/Tools/Engine/renderer-patches/*.patch)
[[ -f ${series[0]} ]] || { echo 'No patches in Tools/Engine/renderer-patches' >&2; exit 1; }
cp -R gfxstream expected
patch -d expected -p1 -F 0 < avo/scripts/gfxstream-patches/0002-hide-linear-astc-sampling.patch
patch -d gfxstream -p1 -F 0 < "${series[0]}"
diff -r expected gfxstream || { echo "${series[0]##*/} no longer matches Avo's patch" >&2; exit 1; }
rm -rf expected
for file in "${series[@]:1}"; do
    patch -d gfxstream -p1 -F 0 < "$file"
done

mvk_series=("$root"/Tools/Engine/moltenvk-patches/*.patch)
[[ -f ${mvk_series[0]} ]] || { echo 'No patches in Tools/Engine/moltenvk-patches' >&2; exit 1; }
for file in "${mvk_series[@]}"; do
    patch -d mvk -p1 -F 0 < "$file"
done

common=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64
        -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 "-DCMAKE_OSX_SYSROOT=$sdk")
cmake -S headers -B headers-build "${common[@]}"
cmake --install headers-build --prefix "$work/header-install"
cmake -S loader -B loader-build "${common[@]}" \
    -DVULKAN_HEADERS_INSTALL_DIR="$work/header-install" -DBUILD_TESTS=OFF
cmake --build loader-build

# Keep local paths out of __FILE__ and object timestamps out of the debug map.
map="-ffile-prefix-map=\"$work\"=."
cmake -S gfxstream -B gfxstream-build "${common[@]}" \
    -DBUILD_STANDALONE=ON -DDEPENDENCY_RESOLUTION=AOSP \
    -DCMAKE_SHARED_LINKER_FLAGS=-Wl,-S,-reproducible \
    "-DCMAKE_C_FLAGS=$map" "-DCMAKE_OBJC_FLAGS=$map" \
    "-DCMAKE_CXX_FLAGS=$map -Wno-error=deprecated-declarations" \
    "-DCMAKE_OBJCXX_FLAGS=$map -Wno-error=deprecated-declarations"
cmake --build gfxstream-build --target gfxstream_backend

# Use the same pre-generated SPIRV-Tools headers as MoltenVK's fetchDependencies.
# Its version script otherwise calls git in a source archive with no history.
(
    cd mvk
    unzip -q -n -d External/SPIRV-Tools Templates/spirv-tools/build.zip
    revision_script=Scripts/gen_moltenvk_rev_hdr.sh
    revision_line="MVK_GIT_REV=$mvk_revision # Modified by Emulatte to use the pinned revision."
    sed -i.bak "s/^MVK_GIT_REV=.*/$revision_line/" "$revision_script"
    grep -qxF "$revision_line" "$revision_script"
    rm "$revision_script.bak"
    settings=(ARCHS=arm64 MACOSX_DEPLOYMENT_TARGET=15.0 CODE_SIGNING_ALLOWED=NO)
    SKIP_PACKAGING=Y xcodebuild -quiet -project ExternalDependencies.xcodeproj \
        -scheme ExternalDependencies-macOS -destination 'generic/platform=macOS' \
        -configuration Release -derivedDataPath "$work/mvk-deps" "${settings[@]}" build
    SKIP_PACKAGING='' PROJECT_DIR="$PWD" CONFIGURATION=Release bash Scripts/create_ext_lib_xcframeworks.sh
    ln -s Release External/build/Latest
    xcodebuild -quiet -project MoltenVK/MoltenVK.xcodeproj -target MoltenVK-macOS-dylib \
        -configuration Release -sdk macosx "${settings[@]}" \
        SYMROOT="$work/mvk-out" OBJROOT="$work/mvk-obj" build
)

mkdir -p "$out/lib64/vulkan" "$out/licenses"
cp "$work/gfxstream-build/libgfxstream_backend.dylib" "$out/lib64/"
cp -L "$work/loader-build/loader/libvulkan.dylib" "$out/lib64/vulkan/"
cp "$work/mvk-out/Release/libMoltenVK.dylib" "$work/mvk/MoltenVK/icd/MoltenVK_icd.json" "$out/lib64/vulkan/"
for file in "$out"/lib64/*.dylib "$out"/lib64/vulkan/*.dylib; do
    lipo "$file" -verify_arch arm64
    codesign --force --sign - --timestamp=none "$file"
    codesign --verify --strict "$file"
done

# The command shaders ship as source. Check them and the CPU symbols even
# when the GPU tests are skipped. Save both outputs so tool failures are fatal.
mvk_lib="$out/lib64/vulkan/libMoltenVK.dylib"
strings -a "$mvk_lib" > "$work/mvk.strings"
nm -arch arm64 "$mvk_lib" > "$work/mvk.symbols"
LC_ALL=C grep -qF 'vertex VaryingsPosTex vtxCmdBlitImage(' "$work/mvk.strings" ||
    { echo 'Missing MoltenVK command shader source' >&2; exit 1; }
LC_ALL=C grep -qF 'vk_icdGetInstanceProcAddr' "$work/mvk.symbols" ||
    { echo 'Missing MoltenVK ICD entry point' >&2; exit 1; }
LC_ALL=C awk '
    /MVKDXTnCodec|decompressDXTnBlock|buildDXTnColourTable|buildDXT5AlphaTable|[cC]mdCopyBufferToImage3DDecompress/ {
        print "MoltenVK still contains the DXTn fallback in " FILENAME
        exit 1
    }
' "$work/mvk.strings" "$work/mvk.symbols" >&2

# Run the tests the series brings against the libraries just built. A renderer
# that fails them does not replace the last one. They need this Mac's GPU but
# no window and no guest, and are not installed. A series without a test's
# patch builds without that test.
tests=gfxstream/host/tests
compile=(xcrun clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min=15.0 -isysroot "$sdk")
if [[ -z ${RENDERER_SKIP_TESTS:-} ]]; then
    "${compile[@]}" -isystem headers/include -x objective-c++ "$root/Tests/Renderer/bc_3d_test.cpp" \
        -framework Metal -framework Foundation -o "$work/bc_3d_test"
    "$work/bc_3d_test" "$out" 2> "$work/bc_3d_test.log" ||
        { tail -n 30 "$work/bc_3d_test.log" >&2; exit 1; }
    "${compile[@]}" -isystem headers/include "$root/Tests/Renderer/parallel_pipeline_test.cpp" \
        -o "$work/parallel_pipeline_test"
    "$work/parallel_pipeline_test" "$out" 2> "$work/parallel_pipeline_test.log" ||
        { tail -n 30 "$work/parallel_pipeline_test.log" >&2; exit 1; }
fi
if [[ -z ${RENDERER_SKIP_TESTS:-} && -f $tests/sequence_number_test.cpp ]]; then
    "${compile[@]}" -I gfxstream/host/common/include -I gfxstream/common/base/include \
        "$tests/sequence_number_test.cpp" -o "$work/sequence_number_test"
    "$work/sequence_number_test"
fi
if [[ -z ${RENDERER_SKIP_TESTS:-} && -f $tests/surface_copy_test.cpp ]]; then
    "${compile[@]}" -I gfxstream/host/include "$tests/surface_copy_test.cpp" \
        -framework IOSurface -framework IOKit -framework CoreFoundation -o "$work/surface_copy_test"
    # MoltenVK lists its extensions on stderr. Show the end of that only on failure.
    "$work/surface_copy_test" "$out" 2> "$work/surface_copy_test.log" ||
        { tail -n 30 "$work/surface_copy_test.log" >&2; exit 1; }
fi
if [[ -z ${RENDERER_SKIP_TESTS:-} && -f $tests/draw_count_test.cpp ]]; then
    # This one stands in for a guest's Vulkan driver, which the library's own
    # entry points can't do. CMake links it with the code the library was made
    # from, and it takes the Vulkan loader and MoltenVK from $out.
    cmake --build gfxstream-build --target draw_count_test
    gfxstream-build/draw_count_test "$out" 2> "$work/draw_count_test.log" ||
        { tail -n 30 "$work/draw_count_test.log" >&2; exit 1; }
fi

# Keep the full set of top-level third-party licences from this gfxstream pin.
for item in gfxstream/LICENSE \
    gfxstream/third_party/{drm,glm,opengl,renderdoc,vulkan}/LICENSE \
    gfxstream/third_party/{android,astc-encoder,fuchsia,qnx,stb,vulkan_docs,x11,xcb}/LICENSE \
    loader/LICENSE.txt loader/LICENSES headers/LICENSE.md headers/LICENSES \
    mvk/LICENSE mvk/External/cereal/LICENSE \
    mvk/External/cereal/include/cereal/external/rapidxml/license.txt mvk/External/SPIRV-Cross/LICENSE \
    mvk/External/SPIRV-Cross/LICENSES mvk/External/SPIRV-Tools/LICENSE \
    mvk/External/SPIRV-Tools/external/spirv-headers/LICENSE \
    mvk/External/Vulkan-Headers/LICENSE.md mvk/External/Vulkan-Headers/LICENSES \
    avo/LICENSE avo/NOTICE; do
    mkdir -p "$out/licenses/$(dirname "$item")"
    cp -R "$item" "$out/licenses/$(dirname "$item")/"
done

# The shader credits ANGLE, but gfxstream only carries ANGLE's older QNX notice.
mkdir -p "$out/licenses/angle"
cp "$root"/ThirdParty/ANGLE/{LICENSE,NOTICE} "$out/licenses/angle/"

# Some upstream licences are templates or differ from the headers used on macOS.
# Copy the first block or line comment, skipping any include guards.
source_notice() {
    awk '
        NR == 1 && /^\/\/( Copyright|$)/ { lines = 1 }
        lines && !/^\/\// { complete = 1; exit }
        /^\/\*/ { block = 1 }
        lines || block { print; if (/Copyright/) found = 1 }
        block && /\*\/$/ { complete = 1; exit }
        END { if (!found || !complete) exit 1 }
    ' "$1" || { echo "Missing source notice in $1" >&2; exit 1; }
}
source_notice loader/loader/cJSON.c > "$out/licenses/loader/cJSON-LICENSE"
grep -q 'Dave Gamble and cJSON contributors' "$out/licenses/loader/cJSON-LICENSE"
opengl=gfxstream/third_party/opengl/include
cross=mvk/External/SPIRV-Cross
spirv=mvk/External/SPIRV-Tools
unified="$spirv/external/spirv-headers/include/spirv/unified1"
# The arm64 loader starts with a bare // and AMD's modification credit
# spans two lines. Keep both headers intact alongside the other notices.
for source in loader/loader/loader_json.c loader/loader/unknown_ext_chain_gas_aarch.S \
    "$spirv/source/disassemble.cpp" \
    gfxstream/third_party/drm/include/drm/drm_fourcc.h \
    gfxstream/third_party/renderdoc/include/renderdoc_app.h \
    gfxstream/third_party/vulkan/include/vulkan/vk_enum_string_helper.h \
    "$opengl"/{GL/GLcorearb,GLES2/gl2,GLES2/gl2ext,GLES3/gl3,GLES3/gl31,GLES3/gl32,KHR/khrplatform}.h \
    "$cross"/{GLSL.std.450.h,spirv.hpp} \
    "$unified"/{GLSL.std.450.h,NonSemanticClspvReflection.h,OpenCL.std.h,spirv.hpp11} \
    "$spirv"/build/{DebugInfo,NonSemanticShaderDebugInfo100,OpenCLDebugInfo100}.h; do
    printf '%s\n' "$source"
    source_notice "$source"
    printf '\n'
done > "$out/licenses/source-notices.txt"

# Keep the wildcard order independent of the build Mac's locale.
export LC_ALL=C
# The dual-licensed files share the terms in their respective LICENSES/ directories.
for source in headers/include/vk_video/*.h headers/include/vulkan/{vk_icd,vk_layer,vk_platform,vulkan}.h \
    headers/include/vulkan/vulkan_{beta,core,macos,metal}.h \
    "$cross"/spirv_{cfg,cross,cross_parsed_ir,glsl,msl,parser,reflect}.{cpp,hpp} \
    "$cross"/spirv_{common,cross_containers,cross_error_handling}.hpp; do
    printf '%s\n' "$source"
    grep 'Copyright ' "$source"
    grep 'SPDX-License-Identifier: Apache-2.0 OR MIT' "$source"
    printf '\n'
done >> "$out/licenses/source-notices.txt"

# Some borrowed code is credited in a block comment below the file header.
source_comment() {
    printf '%s\n' "$1"
    awk -v want="$2" '
        /^[ \t]*\/\*/ { block = 1; text = "" }
        block { text = text $0 "\n"; if (index($0, want)) found = 1 }
        block && /\*\// { block = 0; if (found) { print text; complete = 1; exit } }
        END { if (!complete) exit 1 }
    ' "$1" || { echo "Missing source comment in $1" >&2; exit 1; }
}
cereal=mvk/External/cereal/include/cereal
shader=gfxstream/host/vulkan/emulated_textures/shaders/astc_to_bc3.comp
{
    source_comment "$cereal/details/static_object.hpp" 'Boost Software'
    source_comment "$cereal/details/polymorphic_impl_fwd.hpp" 'Boost Software'
    printf '%s\n' 'The following credit covers the DXTn fallback excluded from this arm64 macOS build.'
    source_comment mvk/MoltenVK/MoltenVK/Utility/MVKCodec.mm 'derived from Wine'
    grep -q 'libANGLE.*EtcToBc.comp' "$shader" || { echo "Missing ANGLE credit in $shader" >&2; exit 1; }
    printf '%s\n' "$shader"
    sed -n '1,/EtcToBc.comp/p' "$shader"
} >> "$out/licenses/source-notices.txt"

# Check what the pinned archives supplied, including every LICENSES/ file.
(cd "$out/licenses" && shasum -a 256 -c "$root/Tools/Engine/renderer-licenses.sha256")

# The top-level Apache texts are templates that name no copyright holders.
# Leave a split "All rights reserved." in the full notice above. The summary
# should end at the holder's name instead of halfway through the sentence.
for tree in gfxstream/{common,host} loader/loader mvk/{Common,MoltenVK,MoltenVKShaderConverter} \
    "$cross" "$spirv/source"; do
    printf '%s/\n' "$tree"
    grep -rhE --include='*.[chm]*' --include='*.def' --include='*.S' 'Copyright (\([Cc]\) )?[0-9]{4}' "$tree" |
        tr -d '\r' | sed 's/^.*Copyright/Copyright/; s/ All rights$//' | sort -u
    printf '\n'
done > "$out/licenses/copyright-holders.txt"

cat > "$out/licenses/INDEX.txt" <<'INDEX'
Emulatte renderer licences

gfxstream/ covers the backend and retains upstream third_party/ licences
for other platforms too. loader/ and headers/ cover the Vulkan loader and
its headers. mvk/ covers MoltenVK and its External/ dependencies.

Avo supplies only scripts/gfxstream-patches/0002-hide-linear-astc-sampling.patch.
It changes gfxstream/host/vulkan/vk_decoder_global_state.cpp to hide sampling
of linear-tiled ASTC LDR formats on macOS. avo/NOTICE covers the wider Avo
project, including the app and engine that this renderer excludes.

Emulatte applies that change as patch 0001 of its gfxstream series, and each
build checks that the patch still does what Avo's file does. The later patches
are Emulatte's own changes to gfxstream, Copyright 2026 Emulatte contributors,
under the Apache License 2.0 in gfxstream/LICENSE. The end of this file lists
every patch with the files it changes. A file that a patch adds carries its
own notice, and copyright-holders.txt repeats its copyright line.
gfxstream/host/vulkan/surface_copy_shaders.h holds the two shaders beside it
as glslang compiled them. It contains no glslang code.

Emulatte patches MoltenVK to exclude the Wine-derived DXTn CPU decoder
and both Metal kernels on arm64 macOS 15 and later. Native BC support
still follows the Metal device. The Wine credit describes the pinned
source. Permission to relicense that code remains unconfirmed.

loader/cJSON-LICENSE and source-notices.txt retain notices from the pinned files.
The full headers for the arm64 loader assembly and the SPIRV-Tools disassembler
preserve the assembly authors and AMD's two-line modification credit.
source-notices.txt also quotes comments crediting Boost, Wine and ANGLE for code in
cereal, MoltenVK and a gfxstream shader. The Wine and ANGLE comments name no licence.
angle/NOTICE and angle/LICENSE cover the adaptation of ANGLE's EtcToBc.comp
in gfxstream's astc_to_bc3.comp.
The Boost text is in mvk/External/cereal/include/cereal/external/rapidxml/license.txt.
MoltenVK does not include rapidxml itself.
copyright-holders.txt lists the copyright lines in each source tree. Some come from
files that the macOS build does not compile.
The SPIRV-Tools build/ headers come from MoltenVK's Templates/spirv-tools/build.zip.
The OpenGL ES headers give no first-publication dates for the SGI licence.
These notices do not establish clearance for redistribution.

INDEX
# Unlike the upstream texts, the list of holders includes the local patches.
holders=$(shasum -a 256 "$out/licenses/copyright-holders.txt" | cut -d ' ' -f 1)
printf 'copyright-holders.txt SHA-256 %s\n\nLicence directory and source revision\n' "$holders" >> "$out/licenses/INDEX.txt"
cat "$work/pins.txt" >> "$out/licenses/INDEX.txt"
patch_index() {
    local file number
    printf '\n%s patches in the order applied, each with the files it changes\n' "$1"
    shift
    for file in "$@"; do
        number=${file##*/}
        awk -v number="${number%%-*}" '
            /^Subject: \[PATCH\] / && !subject { subject = substr($0, 18); print number " " subject }
            /^diff --git a\// { print "  " substr($3, 3) }
            END { if (!subject) exit 1 }
        ' "$file" || { echo "No subject in $file" >&2; exit 1; }
    done
}
patch_index gfxstream "${series[@]}" >> "$out/licenses/INDEX.txt"
patch_index MoltenVK "${mvk_series[@]}" >> "$out/licenses/INDEX.txt"

# Keep the gfxstream suffix and identify the MoltenVK series separately.
mvk_id=$(cat "${mvk_series[@]}" | shasum -a 256 | cut -c 1-12)
gfxstream_id=$(cat "${series[@]}" | shasum -a 256 | cut -c 1-12)
cat > "$out/source.properties" <<METADATA
Pkg.Desc=Emulatte local Metal renderer
Pkg.Revision=emulatte.1
Pkg.BuildId=gfxstream-ec3143b4ac34.loader-1.4.365.moltenvk-1.4.0.avo-8758854-astc.moltenvk-patches-$mvk_id.patches-$gfxstream_id
METADATA

mkdir -p "$root/build"
dest="$root/build/Renderer"
if [[ -e "$dest" || -L "$dest" ]]; then
    if [[ -L "$dest" ]] || ! grep -qxF 'Pkg.Desc=Emulatte local Metal renderer' "$dest/source.properties"; then
        echo "Refusing to replace an unrelated item at $dest" >&2
        exit 1
    fi
    mv "$dest" "$work/previous"
fi
if ! mv "$out" "$dest"; then
    if [[ -d "$work/previous" ]]; then mv "$work/previous" "$dest"; fi
    exit 1
fi
echo "Built $dest"
