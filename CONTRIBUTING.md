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
| [Engine](.github/workflows/engine.yml) | Changes to `Tools/Engine` outside the renderer files, or to `ThirdParty` outside `ThirdParty/ANGLE` |
| [Renderer](.github/workflows/renderer.yml) | Changes to the renderer pins, scripts, gfxstream or MoltenVK patches, `ThirdParty/ANGLE` or `Tests/Renderer` |
| [Android guest](.github/workflows/guest.yml) | `Android/GuestService`, `Android/Image`, `Tests/Android`, `Tests/GuestService`, `Tests/Acceptance/sim` or `Tests/Probe` changes |
| [UI smoke](.github/workflows/ui-smoke.yml) | The Mac app, `Package.swift`, the build script or the acceptance, UI smoke, virtual window or surface probe tests change |

Each workflow above also runs when its own file changes. A new push to a work branch cancels older runs of the same workflow on that branch. Each push to `main` keeps its own runs.

On work branches, [ci_gate.py](Tools/ci_gate.py) skips Mac jobs that the branch does not affect. Update an old branch from `origin/main` before pushing so it uses the current workflows. CI waits for Linux Swift to finish before requesting a Mac. A Linux Swift failure blocks the Mac job only on work branch pushes. CI uses Xcode 27.3 on macOS.

### Prove a regression

Run [Proof](.github/workflows/proof.yml) manually against two full commit IDs available in the public repository. The workflow copies one test file onto the old code. It passes only when the filtered test reports the expected assertion. A build error, an empty selection or a passing test fails the proof.

This example checks that an unrelated workflow used to trigger a Mac job.

```sh
gh workflow run proof.yml -f suite=python -f base_ref=5d9c1230abc7849c7bf38b312f34e974786da553 \
  -f test_ref=13041698a5366014e5071c093185395359f44d98 -f test_file=Tests/CI/test_ci_gate.py \
  -f filter=BranchTests.test_only_ci_workflow_affects_ci -f expected=macos=true
```

For Python, choose a `test_*.py` module in Acceptance, Android, CI, Compatibility, Docs or Probe. For Swift, choose a `*Tests.swift` file in a Swift test target and a Swift test filter. Proof defaults to `swift-linux`. Use `swift-macos` for tests that need a Mac.

### Swift package, on macOS

```sh
swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors
(cd Tests/KernelGuest && GOTOOLCHAIN=local GOWORK=off GOPROXY=off go vet ./...)
```

The Go version is in [go.mod](Tests/KernelGuest/go.mod).

### Swift checks on Linux

A Linux machine can run part of the Swift code. [The Linux guide](Docs/LinuxSwift.md) lists the supported systems and tools.

```sh
swift_bin=$(Tools/linux-swift.sh) && export PATH="$swift_bin:$PATH"
swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors
```

CI runs the last two commands on Ubuntu. When the Linux checks were added, they ran 329 of the 827 Swift tests. A Mac runs all of them.

### Python tests

CI runs these on Linux. They need Python 3 and GNU Make.

```sh
python3 -B -m unittest discover -s Tests/Android -v
python3 -B -m unittest discover -s Tests/Acceptance -v
python3 -B -m unittest discover -s Tests/Compatibility -v
python3 -B -m unittest discover -s Tests/CI -v
python3 -B -m unittest discover -s Tests/PunchLab -v
python3 -B -m unittest discover -s Tests/Docs -v
```

`Tests/Docs` checks the links, anchors and repository paths in the Markdown files.

### Guest service Java tests

CI runs the first command with JDK 17 and JDK 21. The Android guest workflow also runs the second command with JDK 21 and Clang.

```sh
sh Tests/GuestService/run.sh
CXX=clang++ sh Tests/GuestService/run-vdm.sh
```

### Guest service build, on x86-64 Linux

This builds both guest variants, the signed virtual window test APK and the signed [probe app](Tests/Probe/README.md) with the repacker's pinned tools, which it downloads. Keep the work directory outside the repository.

```sh
python3 -B -m unittest -v Tests.Android.test_guest_contract Tests.Android.test_remix_parity Tests.Android.test_vdm_payload
guest=$(mktemp -d)
python3 -B -m unittest discover -s Tests/Probe -v
python3 -B Android/Image/remix/check_guest.py "$guest" --probe --vdm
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
python3 -B Tests/Acceptance/check_engine.py "$work/engine"
Tools/Engine/build-avo-vmm.sh "$work/avo.tar.gz"
Tools/Engine/build-avo-vmm.sh --dev "$work/avo.tar.gz"
```

Then test the release engine. Its tag excludes developer instrumentation.

```sh
cd "$work/engine/engine/hvf"
git switch --detach release
export AVO_VMM_MUTE=1
export TMPDIR=$(mktemp -d /tmp/avo.XXXXXXXX)
cargo test --workspace --locked -- --skip hypervisor_tests
```

CI skips the tests in `hypervisor_tests` modules because its runner has no access to Hypervisor.framework. Last, test the developer engine with its instrumentation and without the release hardening patches.

```sh
git switch --detach developer
cargo test --workspace --locked -- --skip hypervisor_tests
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

The build runs `bc_3d_test`, `parallel_pipeline_test`, `sequence_number_test`, `surface_copy_test` and `draw_count_test`. They need the Mac's GPU. Leave `RENDERER_SKIP_TESTS` unset.

### UI smoke, on macOS

Use a disposable Mac with a logged-in desktop. The [smoke test](Tests/UISmoke/README.md) opens real windows. The `--input` option sends keyboard and mouse events to the session, as it does in CI.

```sh
Tools/build-macos.sh
out=$(mktemp -d)
swiftc -target arm64-apple-macos15.0 -D DEBUG -D SWIFT_PACKAGE \
  "$PWD"/Runtime/{FileLocks,Launchers}/*.swift \
  Tests/UISmoke/AndroidWindow.swift Tests/UISmoke/main.swift -o "$out/windows"
bin=$(swift build --configuration release --scratch-path "${SWIFT_BUILD_PATH:-$PWD/.build}" --show-bin-path)
python3 -Bu Tests/UISmoke/virtual_windows.py "$out/windows" "$bin/VirtualWindowProbe"
"$bin/SurfaceProbe" window-check
python3 -Bu Tests/UISmoke/run.py "$out/windows" "$out/ui-smoke" --input
```

### What no workflow covers

No workflow boots Android. For a change that affects the guest, say in your description what you ran on a device and what you did not. The [first run guide](Docs/FirstRun.md) and [acceptance checks](Tests/Acceptance/README.md) describe device runs.

## Security problems

Do not open a public issue for a vulnerability. Follow [SECURITY.md](SECURITY.md).

## Keep Swift tests from getting stuck

In one hosted run, a test waited in a blocking call for work only another test thread could do. No thread was free. A 30-second stall grew to 303 seconds and 299 tests hit their time limits.

1. Never block a test thread if another test thread or a shared dispatch queue must release it. Use `Thread.detachNewThread` for the work that releases the wait.
2. Fix the cause. Do not lengthen a sleep, deadline or retry window to make a test pass.
3. Never await directly on something the feature has to finish. A time limit does not stop an unstructured task or a blocking read on its own thread.
4. Only assert elapsed time when both bounds hold under load. Otherwise control the clock or wait for an event you can observe.
5. Say what each helper cannot do. Explain what can still block or keep running after the test ends.

The `bounded` helper in Tests/TestSupport/Bounded.swift uses a timer on its own queue. When the timer fires, it requests cancellation. The test still needs a Swift worker to resume and report the failure. If every worker blocks, the helper cannot get the test moving again.

On a Mac, run `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test` to give Swift tasks one worker. This exposes tests that need a second worker to make progress.

Run `python3 -B -m unittest discover -s Tests/CI` to flag new calls for review. The check looks for `DispatchQueue.global`, `Thread.sleep`, `sleep`, `usleep` and `wait` on a `DispatchSemaphore` or `DispatchGroup` it can identify in the same file. Outside `Tests/TestSupport` it also flags `withCheckedContinuation` and `withCheckedThrowingContinuation`.

The check cannot tell which thread will release a wait. It can miss calls inside string interpolation or after a regex literal, semaphores passed as `inout` or held in arrays, and aliases across files. It does not look for `queue.sync`, `waitUntilExit` or `NSCondition.wait`.

For a deliberate use, explain why it is safe on the reported line, for example `// test-wait-ok A dedicated thread signals this semaphore.` Keep the reason when you move the call.

Only refresh the recorded list when assembling a batch after reviewers have checked each branch against these rules. A refresh admits every new occurrence at once and drops entries that have gone. Review the diff in Tests/CI/swift_waits.json before committing it. Never refresh the list to quiet a failure on your own branch. Use the marker with a reason instead.

```sh
python3 -B Tests/CI/test_swift_waits.py --refresh
```
