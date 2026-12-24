#!/system/bin/sh
# shellcheck shell=sh
set -e
package=org.local.emulatte.guest
mode=$(cmd appops get --user 0 "$package" REQUEST_INSTALL_PACKAGES)

# Reset app preferences can leave a default entry with access times.
# A UID override comes first in the output and must stay in effect.
initial="No operations.
Default mode: default"
case "$mode" in
    "$initial"|"REQUEST_INSTALL_PACKAGES: default"|"REQUEST_INSTALL_PACKAGES: default; "*)
        cmd appops set --user 0 "$package" REQUEST_INSTALL_PACKAGES allow
        ;;
esac
