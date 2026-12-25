#!/usr/bin/env bash
set -euo pipefail

[[ $(uname -s) == Linux ]] || exit 0

# Match Xcode 27.3 in CI. See https://www.swift.org/install/linux/tarball/
version=6.4.4
# shellcheck source=/dev/null
. /etc/os-release
case "$ID$VERSION_ID" in
  debian12|debian13|ubuntu22.04|ubuntu24.04|ubuntu26.04) platform=$ID$VERSION_ID ;;
  *) echo "No Swift archive configured for $PRETTY_NAME" >&2; exit 1 ;;
esac
case $(uname -m) in
  x86_64) ;;
  aarch64) platform+=-aarch64 ;;
  *) echo "Unsupported Swift architecture: $(uname -m)" >&2; exit 1 ;;
esac

release=swift-$version-RELEASE
name=$release-$platform
root=$HOME/.local/share/emulatte/swift
bin=$root/$name/usr/bin
if [[ -x $bin/swift ]]; then
  echo "$bin"
  exit 0
fi

if ! command -v sqv >/dev/null && ! command -v gpg >/dev/null; then
  echo "Install sqv or gpg to verify the Swift release." >&2
  exit 1
fi

mkdir -p "$root"
work=$(mktemp -d "$root/.install.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"

url=https://download.swift.org/swift-$version-release/${platform/./}/$release/$name.tar.gz
download() {
  curl -fsSL --compressed -w '%{url_effective} %{content_type} %{size_download} bytes\n' \
    "$1" -o "$2" >&2
}
download https://swift.org/keys/all-keys.asc release.asc
download "$url.sig" swift.tar.gz.sig
download "$url" swift.tar.gz

# Trust only the Swift 6 release key listed at https://www.swift.org/keys/active/
fingerprint=52BB7E3DE28A71BE22EC05FFEF80A866B47A981F
if command -v sqv >/dev/null; then
  signer=$(sqv --keyring release.asc --signature-file swift.tar.gz.sig swift.tar.gz)
else
  export GNUPGHOME=$work
  gpg --batch --no-autostart --import release.asc
  status=$(gpg --batch --status-fd 1 --verify swift.tar.gz.sig swift.tar.gz)
  signer=$(awk '/^\[GNUPG:\] VALIDSIG / {print $3}' <<< "$status")
fi
if [[ $signer != "$fingerprint" ]]; then
  echo "Unexpected Swift release signer: $signer" >&2
  exit 1
fi
tar -xzf swift.tar.gz

# Minimal Debian 13 workers have neither a C SDK nor a linker. APT checks
# each package against its signed indexes. Unpack them beside Swift.
if [[ $ID$VERSION_ID == debian13 && ! -e /usr/include/stdio.h ]]; then
  apt-get download libc6-dev linux-libc-dev libgcc-14-dev libstdc++-14-dev \
    libncurses6 libatomic1 zlib1g zlib1g-dev >&2
  for deb in *.deb; do dpkg-deb -x "$deb" "$name"; done
  triple=$(uname -m)-linux-gnu
  tools=$name/usr/bin
  ln -s /lib "$name/lib"
  if [[ -d /lib64 ]]; then ln -s /lib64 "$name/lib64"; fi
  ln -s "../../$triple/libncurses.so.6" "$name/usr/lib/swift/linux/"
  # Clang finds GCC beside itself, but needs the paths to glibc's startup files.
  cat > "$tools/clang.cfg" <<EOF
-B<CFGDIR>/../lib/$triple/
-L<CFGDIR>/../lib/$triple
-L/usr/lib/$triple
EOF
  cat > "$tools/ld.gold" <<'EOF'
#!/bin/sh
exec "$(dirname "$0")/ld.lld" "$@"
EOF
  # Swift Build resolves SDKROOT as an Apple SDK. Pass the Linux headers
  # straight to the compiler when building or testing a package.
  unlink "$tools/swift"
  unlink "$tools/swiftc"
  cat > "$tools/swift" <<'EOF'
#!/usr/bin/env bash
bin=$(dirname "$0")
sdk=$(realpath "$bin/../..")
case ${0##*/}:${1:-} in
  swift:build|swift:test|swift:run) set -- "$1" -Xswiftc -sdk -Xswiftc "$sdk" "${@:2}" ;;
  *) export SDKROOT=$sdk ;;
esac
exec -a "$0" "$bin/swift-driver" "$@"
EOF
  ln -s swift "$tools/swiftc"
  chmod +x "$tools/swift" "$tools/ld.gold"
fi
# A second worktree may have finished the same install during the download.
mv -nT "$name" "$root/$name"
if [[ ! -x $bin/swift ]]; then
  echo "Incomplete Swift installation at $root/$name" >&2
  exit 1
fi
echo "$bin"
