#!/bin/bash
# Turns renderer-patches/ into an editable Git tree of gfxstream, and back.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
patches="$root/Tools/Engine/renderer-patches"
read -r _ repo revision sha256 < <(grep '^gfxstream ' "$root/Tools/Engine/renderer.sources")

usage() {
    echo "Usage: $0 checkout new-directory" >&2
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
    work=$(mktemp -d "${TMPDIR:-/tmp}/renderer-source.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    # The same archive, and the same check, as build-renderer.sh.
    if [[ -n ${RENDERER_ARCHIVES:-} ]]; then
        cat < "$RENDERER_ARCHIVES/$revision.tgz" > "$work/gfxstream.tgz"
    else
        curl -fsSL --proto '=https' "https://codeload.github.com/$repo/tar.gz/$revision" -o "$work/gfxstream.tgz"
    fi
    printf '%s  %s\n' "$sha256" "$work/gfxstream.tgz" | shasum -a 256 -c -
    mkdir "$work/source"
    tar -xzf "$work/gfxstream.tgz" -C "$work/source" --strip-components 1
    mv "$work/source" "$tree"

    # A fixed committer and fixed dates give everyone the same commit hashes.
    export GIT_COMMITTER_NAME=renderer-source GIT_COMMITTER_EMAIL=renderer-source@localhost
    tree_git init -q -b renderer
    # The archive holds only tracked files, so none of them may be ignored.
    tree_git add -A -f
    GIT_COMMITTER_DATE='2000-01-01T00:00:00Z' tree_git commit -q \
        --author 'gfxstream contributors <gfxstream@localhost>' --date '2000-01-01T00:00:00Z' \
        -m "gfxstream $revision"
    tree_git tag upstream
    patches_hash > "$tree/.git/patches-hash"
    if ! tree_git am -q --committer-date-is-author-date "$patches"/*.patch; then
        echo "Resolve the conflict in $tree, then run git am --continue there." >&2
        exit 1
    fi
    tree_git tag series
    echo "Renderer source is in $tree"
}

export_patches() {
    tree=$(cd "$1" && pwd -P)
    if [[ $(tree_git log -1 --format=%s upstream --) != "gfxstream $revision" ]]; then
        echo "$tree was not made from gfxstream $revision" >&2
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
    # build-renderer.sh checks the first patch against Avo's original.
    if [[ $(tree_git log --format=%an upstream..HEAD | tail -n 1) != 'Avo contributors' ]]; then
        echo "Keep Avo's commit first in $tree." >&2
        exit 1
    fi

    work=$(mktemp -d "${TMPDIR:-/tmp}/renderer-source.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    tree_git format-patch -q -N --zero-commit --full-index --no-signature --no-renames \
        --no-ext-diff --no-color --diff-algorithm=myers -U3 -o "$work" upstream..HEAD
    rm -f "$patches"/*.patch
    mv "$work"/*.patch "$patches/"
    patches_hash > "$tree/.git/patches-hash"
    tree_git tag -f series >/dev/null
    echo "Wrote $patches"
}

case "${1-}:$#" in
    checkout:2) checkout "$2" ;;
    export:2) export_patches "$2" ;;
    *) usage ;;
esac
