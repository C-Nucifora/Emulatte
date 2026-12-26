#!/bin/bash
# Turns patches/ into an editable Git tree of the engine, and back.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
patches="$root/Tools/Engine/patches"
source "$root/Tools/Engine/avo-source.sh"

usage() {
    echo "Usage: $0 checkout new-directory [avo.tar.gz]" >&2
    echo "       $0 export directory" >&2
    exit 2
}

# Personal Git settings can change patch text, so leave them out.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_DIFF_OPTS GIT_EXTERNAL_DIFF
tree_git() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$tree" "$@"
}

patches_hash() {
    (cd "$patches" && shasum -a 256 -- *.patch) | shasum -a 256
}

# The build selects variants by filename. Export and the variant tags use
# commit subjects. Both must put developer instrumentation last.
check_order() {
    awk -v mode="${1:-subjects}" '
        (mode == "files" ? /^....-developer-/ : /^developer /) { developer = 1; next }
        !developer && (mode == "files" ? /^....-harden-/ : /^harden /) { hardening = 1; next }
        hardening || developer {
            print "Out of order engine patch: " $0
            print "Put common patches first, then harden patches, then developer patches."
            exit 1
        }' >&2
}

checkout() {
    if [[ -e $1 || -L $1 ]]; then
        echo "$1 already exists" >&2
        exit 1
    fi
    tree=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    if [[ $tree == "$root"/* ]]; then
        echo "Choose a directory outside $root" >&2
        exit 1
    fi
    (cd "$patches" && printf '%s\n' *.patch) | check_order files
    work=$(mktemp -d "${TMPDIR:-/tmp}/engine-source.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    mkdir "$work/source"
    unpack_avo "$root/ThirdParty/AvoEngine" "$work" "$work/source" "${2-}"
    mv "$work/source" "$tree"

    # A fixed committer and fixed dates give everyone the same commit hashes.
    export GIT_COMMITTER_NAME=engine-source GIT_COMMITTER_EMAIL=engine-source@localhost
    tree_git init -q -b engine
    echo target/ >> "$tree/.git/info/exclude"
    tree_git add -A
    GIT_COMMITTER_DATE='2000-01-01T00:00:00Z' tree_git commit -q \
        --author 'Avo contributors <avo@localhost>' --date '2000-01-01T00:00:00Z' -m "avo $avo_revision"
    tree_git tag upstream
    patches_hash > "$tree/.git/patches-hash"
    if ! tree_git am -q --committer-date-is-author-date "$patches"/*.patch; then
        echo "Resolve the conflict in $tree, then run git am --continue there." >&2
        exit 1
    fi
    tree_git log --reverse --format=%s upstream..HEAD | check_order
    tree_git tag series
    # Keep the editable history linear. Tag the exact inputs to each build.
    local first release
    first=$(tree_git log --reverse --format='%H %s' upstream..series | awk '$2 == "harden" && !seen++ {print $1}')
    release=$(tree_git log --reverse --format='%H %s' upstream..series | awk '$2 == "developer" && !seen++ {print $1}')
    if [[ -n $release ]]; then
        tree_git tag release "$release^"
        tree_git switch -q --detach "${first:?Missing hardening patch}^"
        tree_git am -q --committer-date-is-author-date "$patches"/????-developer-*.patch
        tree_git tag developer
        tree_git switch -q engine
    else
        tree_git tag release series
        tree_git tag developer "${first:?Missing hardening patch}^"
    fi
    echo "Engine source is in $tree/engine/hvf"
}

export_patches() {
    tree=$(cd "$1" && pwd -P)
    if [[ $(tree_git log -1 --format=%s upstream --) != "avo $avo_revision" ]]; then
        echo "$tree was not made from Avo $avo_revision" >&2
        exit 1
    fi
    if [[ -d $tree/.git/rebase-merge || -d $tree/.git/rebase-apply || -n $(git -C "$tree" status --porcelain) ]]; then
        echo "Commit or discard the changes in $tree first." >&2
        exit 1
    fi
    if ! tree_git merge-base --is-ancestor upstream HEAD || [[ -n $(tree_git rev-list --merges upstream..HEAD) ]]; then
        echo "The commits in $tree must be a straight line from the upstream tag." >&2
        exit 1
    fi
    if [[ $(patches_hash) != "$(cat "$tree/.git/patches-hash")" ]]; then
        echo "$patches changed after this tree was made. Move your work to a new tree." >&2
        exit 1
    fi
    tree_git log --reverse --format=%s upstream..HEAD | check_order

    work=$(mktemp -d "${TMPDIR:-/tmp}/engine-source.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    tree_git format-patch -q -N --zero-commit --full-index --no-signature --no-renames \
        --no-ext-diff --no-color --diff-algorithm=myers -U3 -o "$work" upstream..HEAD
    if ! compgen -G "$work/*.patch" >/dev/null; then
        echo "No commits after the upstream tag in $tree" >&2
        exit 1
    fi
    rm -f "$patches"/*.patch
    mv "$work"/*.patch "$patches/"
    patches_hash > "$tree/.git/patches-hash"
    tree_git tag -f series >/dev/null
    echo "Wrote $patches"
}

case "${1-}:$#" in
    checkout:2|checkout:3) checkout "${@:2}" ;;
    export:2) export_patches "$2" ;;
    *) usage ;;
esac
