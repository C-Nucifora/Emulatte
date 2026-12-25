#!/bin/sh
folder=$(dirname "$0")
echo "$@" >> "$folder/calls"
# shellcheck source=/dev/null
. "$folder/response"
