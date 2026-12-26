# Check Swift code on Linux

Run these commands at the repository root. Repeat the first line in each new shell.

```sh
swift_bin=$(Tools/linux-swift.sh) && export PATH="$swift_bin:$PATH"
swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors
```

Two seeded fuzzers are run by hand. `Tools/fuzz-json-scan.sh 0 1000000` compares the JSON
scan with `JSONDecoder`, and `Tools/fuzz-inspector.sh xml 0 1000000 /tmp/fuzz` mutates
packages. The second takes `xml`, `table`, `archive` or `batch`.

The installer verifies Swift 6.4.4 with the [Swift 6 release key](https://www.swift.org/keys/active/)
and installs it under `~/.local/share/emulatte/swift`. It needs Bash, curl, tar and
either sqv or GnuPG. It supports Debian 12 and 13 and Ubuntu 22.04, 24.04 and
26.04 on x86-64 and ARM64. Use a host with the C build tools and zlib headers.
On minimal Debian 13 workers the installer can unpack them locally with APT.
If a proxy blocks swift.org, unset `HTTPS_PROXY`, `https_proxy`, `ALL_PROXY` and
`all_proxy` for the install command.

Linux runs 353 Swift tests as of 25 December 2026, and the number moves with
most changes. The macOS job runs all of them. Linux checks APK parsing, engine messages and
sockets, controls, text composition, window geometry, lifecycle, camera and
location rules, feature checks, launcher labels and capture names. Linux also
checks instance storage, update and rollback decisions, engine commands against
a simulator and the rules for accessibility consent.

## What still needs a Mac

The macOS job builds the full package and runs every suite. Use it for the
player and surface probe, Metal and IOSurface, capture and icon decoding,
the accessibility bridge, keyboard and pointer events, profile storage, launcher bundles
and signing, socket peer identity, guest requests, image downloads, runtime
setup, alert buttons and diagnostics.
