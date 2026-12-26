#!/bin/bash
# remove-test-root.sh ROOT
# Removes the temporary folder of the engine's tests. A test may have left a
# disk image mounted in it, and removing the folder would then delete what is
# on that volume. Detaches such volumes first, with 60 seconds for each. If one
# stays, keeps the folder and fails.
set -euo pipefail

root=$(cd "${1:?Usage: $0 folder}" && pwd -P)
if [[ ! $root =~ ^/(private/)?tmp/avo\.[A-Za-z0-9]+$ ]]; then
    echo "$root is not a folder that the workflow makes" >&2
    exit 2
fi
# On macOS pwd -P expands /tmp to /private/tmp. Match either spelling
# in the mount table only when they name the same directory.
alias_root=$root
if [[ $root == /private/tmp/* && /tmp -ef /private/tmp ]]; then
    alias_root=/tmp/${root##*/}
fi

# Seconds for one detach. The tests of this script use fewer.
limit=${DETACH_LIMIT:-60}

# Ends `hdiutil` with everything it started once its time is up. macOS has no
# `timeout`. Job control gives the command a process group of its own.
detach() {
    local pid end=$((SECONDS + limit))
    set -m
    hdiutil detach -force "$1" < /dev/null >&2 &
    pid=$!
    set +m
    while kill -0 "$pid" 2>/dev/null; do
        if ((SECONDS >= end)); then
            echo "hdiutil did not detach $1 in $limit seconds" >&2
            kill -KILL -- "-$pid" 2>/dev/null || true
            break
        fi
        sleep 0.1
    done
    wait "$pid" 2>/dev/null
}

# The last ones first, so that a volume inside another goes before it.
volumes() {
    local table path
    table=$(mount) || return 1
    while IFS= read -r path; do
        path=${path#* on }
        path=${path% (*}
        # Only Linux adds " type fs" after the mount point.
        if [[ $OSTYPE == linux* ]]; then path=${path% type *}; fi
        # Sort nested mounts under one name even if the table mixes spellings.
        if [[ $path == "$alias_root" || $path == "$alias_root"/* ]]; then
            path=$root${path#"$alias_root"}
        fi
        if [[ $path == "$root" || $path == "$root"/* ]]; then
            printf '%s\n' "$path"
        fi
    done <<< "$table" | sort -r
}

found=$(volumes)
while IFS= read -r path; do
    if [[ -n $path ]]; then
        echo "Detaching $path, which a test left mounted" >&2
        detach "$path" || true
    fi
done <<< "$found"

left=$(volumes)
if [[ -n $left ]]; then
    echo "::error::Still mounted, so $root stays: $left" >&2
    exit 1
fi
# A volume can appear under the test root after the last mount check.
if [[ $OSTYPE == darwin* ]]; then
    rm -rf -x "$root"
else
    rm -rf --one-file-system "$root"
fi
