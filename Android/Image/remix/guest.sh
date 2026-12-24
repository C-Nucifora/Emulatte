#!/usr/bin/env bash
set -eu
exec "$(dirname "$0")/remix.py" --guest-only "$@"
