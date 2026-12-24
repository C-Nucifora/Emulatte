# shellcheck shell=bash
# The Avo pin, for build-avo-vmm.sh and engine-source.sh to source.
avo_revision=8758854f168bcc1f13e9988e3177d2f03407994a
avo_sha256=2e0ab75cfeb6eef371c528679b4b14bed79a3a5e1cac2a521588462519a2915d

# unpack_avo NOTICES WORK DIR [avo.tar.gz]
# Fetches or copies the archive into WORK, checks it, and unpacks the engine
# into DIR. Fails if the licences no longer match the copies in NOTICES.
unpack_avo() {
    local notices=$1 work=$2 dir=$3 top="avo-$avo_revision"
    if [[ -n ${4-} ]]; then
        cat < "$4" > "$work/avo.tar.gz"
    else
        curl -fsS "https://codeload.github.com/nizwar/avo/tar.gz/$avo_revision" -o "$work/avo.tar.gz"
    fi
    printf '%s  %s\n' "$avo_sha256" "$work/avo.tar.gz" | shasum -a 256 -c -
    tar -xzf "$work/avo.tar.gz" -C "$dir" --strip-components 1 \
        "$top/LICENSE" "$top/NOTICE" \
        "$top/engine/hvf" \
        "$top/guest/gfxsync/src/frag_outputs.c" \
        "$top/guest/gfxsync/src/frag_outputs.h"
    cmp "$dir/LICENSE" "$notices/LICENSE"
    cmp "$dir/NOTICE" "$notices/NOTICE"
}
