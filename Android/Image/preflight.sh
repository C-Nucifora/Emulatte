#!/usr/bin/env bash
# Checks whether this host can sync and build the player image. Changes nothing.
#
# Usage: preflight.sh [AOSP_DIR]   (default: current directory; need not exist)
#
# Exit 0: nothing blocks a build. Read the warnings.
# Exit 1: at least one FAIL.
# Exit 2: wrong usage.
#
# FAIL is only for things the build, repo or the AOSP docs require outright.
# Documented sizing (disk, RAM) is a WARN.

set -u

failures=0
warnings=0

pass() { printf 'PASS  %s\n' "$*"; }
info() { printf 'INFO  %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*"; warnings=$((warnings + 1)); }
fail() { printf 'FAIL  %s\n' "$*"; failures=$((failures + 1)); }

usage() {
  printf 'usage: %s [AOSP_DIR]\n' "${0##*/}" >&2
  exit 2
}

# version_at_least HAVE NEED, comparing up to three dot-separated numbers.
version_at_least() {
  local IFS=. i have need
  read -r -a have <<<"$1"
  read -r -a need <<<"$2"
  for i in 0 1 2; do
    local h=${have[i]:-0} n=${need[i]:-0}
    h=${h%%[!0-9]*}
    n=${n%%[!0-9]*}
    ((10#${h:-0} > 10#${n:-0})) && return 0
    ((10#${h:-0} < 10#${n:-0})) && return 1
  done
  return 0
}

# Prints the nearest existing directory at or above $1, with symlinks resolved.
existing_dir() {
  local path=$1
  while [ ! -d "$path" ]; do
    # A file or dangling symlink blocks creation of everything below it.
    while [[ $path == */ && $path != / ]]; do path=${path%/}; done
    if [ -e "$path" ] || [ -L "$path" ] || [ "$path" = / ]; then
      return 1
    fi
    path=$(dirname -- "$path") || return 1
  done
  (cd -- "$path" 2>/dev/null && pwd -P)
}

# Looks up an existing name with its case swapped. Prints sensitive,
# insensitive or unknown. Creating probe files would be simpler but writes.
case_sensitivity() {
  local dir=$1 entry name swapped parent
  for entry in "$dir"/* "$dir"/.[!.]* "$dir"; do
    [ -e "$entry" ] || continue
    name=${entry##*/}
    parent=${entry%/*}
    swapped=$(printf '%s' "$name" | tr 'a-zA-Z' 'A-Za-z')
    [ "$swapped" != "$name" ] || continue
    if [ "$parent/$swapped" -ef "$entry" ]; then
      echo insensitive
    else
      echo sensitive
    fi
    return
  done
  echo unknown
}

# Return the directory to use for disk accounting in the named variable.
check_tree() {
  local label=$1 path=$2 base
  if ! base=$(existing_dir "$path"); then
    fail "$label cannot use $path as a directory. Check the path and its parents"
    return
  fi
  # Soong starts in the physical source directory even with a separate OUT_DIR.
  if [[ $path == *' '* ]]; then
    fail "$label path contains a space, which the build rejects: $path"
  elif [[ $label == "source tree" && $base == *' '* ]]; then
    fail "$label resolves through a directory with a space, which the build rejects: $base"
  else
    pass "$label path has no spaces: $path"
  fi
  printf -v "$3" '%s' "$base"
  if [ -w "$base" ] && [ -x "$base" ]; then
    pass "$label is writable at $base"
  else
    fail "$label is not writable at $base"
  fi
  [ "$label" != DIST_DIR ] || return
  case $(case_sensitivity "$base") in
    sensitive) pass "$label filesystem is case-sensitive" ;;
    insensitive) fail "$label filesystem is case-insensitive, which the build rejects" ;;
    *) warn "$label: could not test case sensitivity; the build rejects case-insensitive filesystems" ;;
  esac
}

# check_disk LABEL PATH NEED_GB WHAT
check_disk() {
  local label=$1 base=$2 free_kb free_gb
  free_kb=$(df -Pk "$base" 2>/dev/null | awk 'NR == 2 { print $4 }')
  if [ -z "$free_kb" ]; then
    warn "$label: could not read free disk space"
    return
  fi
  free_gb=$((free_kb * 1024 / 1000000000))
  if (($3 == 0)); then
    info "$label has $free_gb GB free"
  elif ((free_gb >= $3)); then
    pass "$label has $free_gb GB free; AOSP documents $3 GB $4"
  else
    warn "$label has $free_gb GB free; AOSP documents $3 GB $4. Expect to run out of space"
  fi
}

# Soong cleans . and .. before resolving any symlinks in the output path.
build_path() {
  local path=$1
  [[ $path == /* ]] || path=$top/$path
  realpath -ms -- "$path" 2>/dev/null || printf '%s\n' "$path"
}

# A cgroup inherits every memory.max up to the visible cgroup v2 root.
build_ram_bytes() {
  local bytes=$1 group limit
  group=$(awk '/^0::/ { print substr($0, 4); exit }' /proc/self/cgroup 2>/dev/null)
  if [[ $group == /* && $group/ != */../* ]]; then
    group=${group%/}
    while :; do
      limit=$(cat "/sys/fs/cgroup$group/memory.max" 2>/dev/null)
      # Discard oversized values before Bash converts them to signed integers.
      if [[ $limit =~ ^[0-9]+$ && ${#limit} -le ${#bytes} ]] && ((10#$limit < bytes)); then
        bytes=$((10#$limit))
      fi
      [ -n "$group" ] || break
      group=${group%/*}
    done
  fi
  echo "$bytes"
}

[ $# -le 1 ] || usage
case ${1:-} in
  -*) usage ;;
esac

source_dir=${1:-$PWD}
case $source_dir in
  /*) ;;
  *) source_dir=$PWD/$source_dir ;;
esac
if [ -e "$source_dir" ] && [ ! -d "$source_dir" ]; then
  printf '%s is not a directory\n' "$source_dir" >&2
  exit 2
fi

# Host

os=$(uname -s)
if [ "$os" = Linux ]; then
  pass "host OS is Linux"
else
  fail "host OS is $os; Android 17 builds only on Linux"
fi

arch=$(uname -m)
if [ "$arch" = x86_64 ]; then
  pass "host CPU is x86_64"
else
  fail "host CPU is $arch; AOSP requires a 64-bit x86 build host"
fi

glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{ print $2 }')
if [ -z "$glibc" ]; then
  fail "glibc not found; AOSP requires glibc 2.17 or later"
elif version_at_least "$glibc" 2.17; then
  pass "glibc $glibc"
else
  fail "glibc $glibc; AOSP requires 2.17 or later"
fi

if [ -r /etc/os-release ]; then
  distro=$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"')
  release=$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"')
  if [ "$distro" = ubuntu ]; then
    if version_at_least "$release" 18.04; then
      pass "Ubuntu $release"
    else
      fail "Ubuntu $release; AOSP requires 18.04 or later"
    fi
  else
    info "distribution is ${distro:-unknown} ${release}"
  fi
fi

# Tools. The source tree ships its own JDK, make and build-time Python.

if command -v git >/dev/null 2>&1; then
  git_version=$(git --version | awk '{ print $3 }')
  if version_at_least "$git_version" 1.7.9; then
    pass "git $git_version"
  else
    fail "git $git_version; the repo launcher needs 1.7.9 or later"
  fi
  if [ -z "$(git config --global user.name)" ] || [ -z "$(git config --global user.email)" ]; then
    warn "no global git user.name and user.email; repo init asks for them"
  fi
else
  fail "git is not installed"
fi

if command -v python3 >/dev/null 2>&1; then
  python_version=$(python3 -V 2>&1 | awk '{ print $2 }')
  if version_at_least "$python_version" 3.6; then
    pass "python3 $python_version"
    if ! version_at_least "$python_version" 3.10; then
      warn "Python 3.10 or later is needed to check the player archive before signing"
    fi
  else
    fail "python3 $python_version; the repo launcher needs 3.6 or later"
  fi
else
  fail "python3 is not installed; the repo launcher needs it"
fi

if command -v repo >/dev/null 2>&1; then
  pass "repo launcher found at $(command -v repo)"
else
  fail "repo launcher is not on PATH; see https://source.android.com/docs/setup/download"
fi

# Soong lets the build run these from the host PATH.
missing=
for tool in diff expr hexdump openssl rsync tr unzip zip; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if [ -z "$missing" ]; then
  pass "host tools used by the build are present"
else
  warn "missing host tools the build may call:$missing"
fi

# Source and output trees

source_base=
out_base=
dist_base=
check_tree "source tree" "$source_dir" source_base
top=$(realpath -m -- "$source_dir" 2>/dev/null) || top=$source_dir

# ui/build/config.go distinguishes an empty environment variable from an unset one.
out=out
if [[ ${OUT_DIR+x} ]]; then
  out=$OUT_DIR
elif [[ ${OUT_DIR_COMMON_BASE+x} ]]; then
  out=${OUT_DIR_COMMON_BASE:+$OUT_DIR_COMMON_BASE/}${top##*/}
fi
out_dir=$(build_path "$out")
dist_dir=$(build_path "${DIST_DIR-$out_dir/dist}")
if [[ $out_dir == "$top" || $out_dir -ef $top ]]; then
  fail "OUT_DIR resolves to the source root. Unset it or choose another directory"
elif [[ -n $source_base || $out == /* ]]; then
  check_tree OUT_DIR "$out_dir" out_base
fi
if [[ -n $out_base || ${DIST_DIR+x} ]]; then
  check_tree DIST_DIR "$dist_dir" dist_base
fi
if [[ ${BUILD_NUMBER+x} && ! $BUILD_NUMBER =~ ^[0-9]+$ ]]; then
  warn "Use a numeric BUILD_NUMBER before lunch for a build you plan to sign"
fi

# A repo init alone has not paid the cost of a sync. These markers estimate
# space only. They cannot certify a complete checkout.
populated=false
if [[ -f $source_dir/.repo/manifest.xml && -f $source_dir/build/make/core/envsetup.mk &&
      -f $source_dir/build/soong/root.bp && -f $source_dir/device/google/cuttlefish/vsoc_arm64_only/phone/aosp_cf.mk ]]; then
  populated=true
fi
source_device=$(stat -Lc %d -- "$source_base" 2>/dev/null) || source_device=
out_device=$(stat -Lc %d -- "$out_base" 2>/dev/null) || out_device=
if [[ -n $source_base ]]; then
  if [[ -n $source_device && -n $out_device && $source_device != "$out_device" ]]; then
    if $populated; then
      check_disk "source tree" "$source_base" 0
    else
      check_disk "source tree" "$source_base" 250 "to check out the source"
    fi
  elif $populated; then
    check_disk "source tree" "$source_base" 150 "to build an existing checkout"
  else
    check_disk "source tree" "$source_base" 400 "to check out and build"
  fi
fi
if [[ -n $out_base && ( -z $source_device || $source_device != "$out_device" ) ]]; then
  check_disk OUT_DIR "$out_base" 150 "to build"
fi
if [[ -n $dist_base ]]; then
  dist_device=$(stat -Lc %d -- "$dist_base" 2>/dev/null) || dist_device=
  if [[ -z $dist_device || ( $dist_device != "$out_device" && $dist_device != "$source_device" ) ]]; then
    check_disk DIST_DIR "$dist_base" 0
  fi
fi

# Memory and sandbox

mem_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null)
if [ -n "$mem_kb" ]; then
  swap_kb=$(awk '/^SwapTotal:/ { print $2 }' /proc/meminfo)
  physical_bytes=$((mem_kb * 1024))
  mem_bytes=$(build_ram_bytes "$physical_bytes")
  ram="$((mem_bytes / 1000000000)) GB RAM"
  if ((mem_bytes < physical_bytes)); then
    ram="$ram for the build (cgroup v2 memory.max, $((physical_bytes / 1000000000)) GB physical RAM)"
  fi
  if ((mem_bytes >= 64 * 1000000000)); then
    pass "$ram; AOSP documents a 64 GB minimum"
  elif ((mem_bytes <= 16 * 1024 * 1024 * 1024)); then
    warn "$ram; AOSP documents 64 GB and Soong warns at 16 GiB or less"
  else
    warn "$ram; AOSP documents a 64 GB minimum. The build may run out of memory"
  fi
  info "swap: $((swap_kb * 1024 / 1000000000)) GB"
else
  warn "could not read memory size"
fi

info "CPUs: $(getconf _NPROCESSORS_ONLN 2>/dev/null || echo unknown)"

userns_limit=/proc/sys/user/max_user_namespaces
apparmor_userns=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
if { [ -r "$userns_limit" ] && [ "$(cat "$userns_limit")" = 0 ]; } ||
  { [ -r "$apparmor_userns" ] && [ "$(cat "$apparmor_userns")" = 1 ]; }; then
  warn "unprivileged user namespaces are restricted; Soong may build without its nsjail sandbox"
fi

if [ "$os" = Linux ] && [ ! -e /dev/kvm ]; then
  info "no /dev/kvm; not needed to build, needed to launch Cuttlefish with acceleration"
fi

printf '\n%d failed, %d warnings\n' "$failures" "$warnings"
((failures == 0))
