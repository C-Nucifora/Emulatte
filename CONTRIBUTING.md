# Contributing

## Branches

Work on a branch named `work/<name>`, based on `main`. Pushes to `main` and `work/**` run the workflows, and so do pull requests. History on `main` is linear, with no merge commits.

## Commits

- Write the message in lower case, with no punctuation, in at most eight words. Say what the commit does, as in `hide bluetooth controls that cannot work`.
- Make one logical change per commit.
- Commits on `main` are signed.
- Keep build output and caches out. [.gitignore](.gitignore) covers the usual folders. Android images, private keys and downloaded archives stay outside the repository.

## Changes that need more than code

- Document a new limit or default where you introduce it. The [engine](Tools/Engine/README.md#defaults-and-limits) and [image package](Tools/Release/image-package.md#limits) guides show the form.
- Change the engine and renderer patches through [engine-source.sh](Tools/Engine/README.md#change-the-engine-source) and [renderer-source.sh](Tools/Engine/README.md#change-the-renderer-source). Do not edit the patch files by hand.
- When you add a dependency or move a pin, update [Docs/Licences.md](Docs/Licences.md) and [NOTICE](NOTICE).

Section 5 of the [licence](LICENSE) covers the contributions you submit.

## Checks

The workflows in [.github/workflows](.github/workflows) are the gate. Run the ones your change touches before you push. Run the commands from the repository root.

| Workflow | Runs when |
| --- | --- |
| [CI](.github/workflows/ci.yml) | Always |
| [Engine](.github/workflows/engine.yml) | `Tools/Engine` apart from the renderer files, or `ThirdParty`, changes |
| [Renderer](.github/workflows/renderer.yml) | The renderer pins, scripts or patches change |
| [Android guest](.github/workflows/guest.yml) | `Android/GuestService`, `Android/Image` or `Tests/Android` changes |
| [UI smoke](.github/workflows/ui-smoke.yml) | The Mac app, `Package.swift`, the build script or the acceptance and smoke tests change |

Each workflow also runs when its own file changes. On pushes to work branches, [ci_gate.py](Tools/ci_gate.py) can skip a macOS job that the branch does not affect. CI uses Xcode 27.3 on macOS.

### Swift package, on macOS

```sh
swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors
(cd Tests/KernelGuest && GOTOOLCHAIN=local GOWORK=off GOPROXY=off go vet ./...)
```

The Go version is in [go.mod](Tests/KernelGuest/go.mod).

### Python tests

CI runs these on Linux. They need Python 3 and GNU Make.

```sh
python3 -B -m unittest discover -s Tests/Android -v
python3 -B -m unittest discover -s Tests/Acceptance -v
python3 -B -m unittest discover -s Tests/Compatibility -v
python3 -B -m unittest discover -s Tests/CI -v
```

### Guest service Java tests

CI runs this once with JDK 17 and once with JDK 21.

```sh
sh Tests/GuestService/run.sh
```

### Guest service build, on x86-64 Linux

This builds the unsigned guest APK with the repacker's pinned tools, which it downloads. Keep the work directory outside the repository.

```sh
python3 -B -m unittest -v Tests.Android.test_guest_contract Tests.Android.test_remix_parity
guest=$(mktemp -d)
python3 -B Android/Image/remix/check_guest.py "$guest"
```

### Linux guest program

```sh
(
  cd Tests/KernelGuest
  export GOTOOLCHAIN=local GOWORK=off GOPROXY=off CGO_ENABLED=0
  GOOS=linux GOARCH=amd64 go vet -buildvcs=false ./...
  GOOS=linux GOARCH=amd64 go test -buildvcs=false -v ./...
  GOOS=linux GOARCH=arm64 go vet -buildvcs=false ./...
  GOOS=linux GOARCH=arm64 go build -buildvcs=false -trimpath -ldflags="-s -w" \
    -o "${TMPDIR:-/tmp}/kernel-guest-init-arm64" .
)
```

### Shell scripts

```sh
git ls-files -z '*.sh' | xargs -0 shellcheck
```

### Engine, on an Apple silicon Mac

Run these in one Bash shell. They check that the patches survive a round trip, then build both engines.

```sh
source Tools/Engine/avo-source.sh
work=$(mktemp -d)
curl -fsS "https://codeload.github.com/nizwar/avo/tar.gz/$avo_revision" -o "$work/avo.tar.gz"
cp -R Tools/Engine/patches "$work/original"
Tools/Engine/engine-source.sh checkout "$work/engine" "$work/avo.tar.gz"
Tools/Engine/engine-source.sh export "$work/engine"
diff -ru "$work/original" Tools/Engine/patches
Tools/Engine/build-avo-vmm.sh "$work/avo.tar.gz"
Tools/Engine/build-avo-vmm.sh --dev "$work/avo.tar.gz"
```

Then test the release engine, which has every patch.

```sh
cd "$work/engine/engine/hvf"
export AVO_VMM_MUTE=1
export TMPDIR=$(mktemp -d /tmp/avo.XXXXXXXX)
skip=()
for test in tiny_guest_traps_mmio_and_psci \
    machine::pause_tests::a_pause_stops_the_vcpus_and_their_counter \
    machine::pause_tests::each_vcpu_reports_its_clusters_core \
    machine::pause_tests::memory_given_back_is_the_macs_again \
    machine::pause_tests::a_vcpu_waits_for_memory_on_its_way_and_goes_on; do
  skip+=(--skip "$test")
done
cargo test --workspace --locked -- --exact "${skip[@]}"
```

CI skips those five because its runner has no access to Hypervisor.framework. Last, test the developer engine from the commit before the first hardening patch.

```sh
harden=$(git log --reverse --format='%H %s' upstream..series | awk '$2 == "harden" {print $1; exit}')
git switch --detach "${harden:?}^"
cargo test --workspace --locked -- --exact "${skip[@]}"
```

### Renderer, on an Apple silicon Mac

```sh
work=$(mktemp -d)
cp -R Tools/Engine/renderer-patches "$work/original"
Tools/Engine/renderer-source.sh checkout "$work/renderer"
Tools/Engine/renderer-source.sh export "$work/renderer"
diff -ru "$work/original" Tools/Engine/renderer-patches
Tools/Engine/build-renderer.sh
```

The build runs `sequence_number_test` and `surface_copy_test` on the Mac's GPU. Leave `RENDERER_SKIP_TESTS` unset.

### UI smoke, on macOS

This opens real windows in your session. The [test guide](Tests/UISmoke/README.md) asks for a disposable machine.

```sh
Tools/build-macos.sh
out=$(mktemp -d)
swiftc -target arm64-apple-macos15.0 -D DEBUG -D SWIFT_PACKAGE \
  "$PWD"/Runtime/Launchers/*.swift Tests/UISmoke/main.swift -o "$out/windows"
python3 -Bu Tests/UISmoke/run.py "$out/windows" "$out/ui-smoke"
```

### What no workflow covers

No workflow boots Android. For a change that affects the guest, say in your description what you ran on a device and what you did not. The [first run guide](Docs/FirstRun.md) and [acceptance checks](Tests/Acceptance/README.md) describe device runs.

## Security problems

Do not open a public issue for a vulnerability. Follow [SECURITY.md](SECURITY.md).
