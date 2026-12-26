#!/bin/bash
# remove-test-root.sh ROOT
# Removes the temporary folder of the engine's tests. A test may have left a
# disk image mounted in it, and removing the folder would then delete what is
# on that volume. Detaches such volumes first. If one stays, keeps the folder
# and fails.
set -euo pipefail

root=$(cd "${1:?Usage: $0 folder}" && pwd -P)
if [[ ! $root =~ ^/(private/)?tmp/avo\.[A-Za-z0-9]+$ ]]; then
    echo "$root is not a folder that the workflow makes" >&2
    exit 2
fi

# The last ones first, so that a volume inside another goes before it.
volumes() {
    local table path
    table=$(mount) || return 1
    while IFS= read -r path; do
        path=${path#* on }
        path=${path% (*}
        # Linux also names the type there.
        path=${path% type *}
        if [[ $path == "$root" || $path == "$root"/* ]]; then
            printf '%s\n' "$path"
        fi
    done <<< "$table" | sort -r
}

found=$(volumes)
while IFS= read -r path; do
    if [[ -n $path ]]; then
        echo "Detaching $path, which a test left mounted" >&2
        hdiutil detach -force "$path" >&2 || true
    fi
done <<< "$found"

left=$(volumes)
if [[ -n $left ]]; then
    echo "::error::Still mounted, so $root stays: $left" >&2
    exit 1
fi
rm -rf "$root"
