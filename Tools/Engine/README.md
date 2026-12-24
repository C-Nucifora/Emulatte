# Local engine and GPU renderer

These scripts build `avo-vmm` and an optional Metal renderer from pinned sources, for local development on an Apple Silicon Mac with macOS 15 or later. Run the commands from the project root in an arm64 shell.

Neither script downloads an Avo release binary or starts a VM.

## Build the engine

Use Xcode Command Line Tools, Python 3.9 or later and a current stable Rust toolchain. The toolchain needs its copyright report and the licence texts for its standard library dependencies. Some distributions supply those texts with `rust-src`.

```sh
Tools/Engine/build-avo-vmm.sh
```

The script downloads Avo at commit `8758854f168bcc1f13e9988e3177d2f03407994a`, checks the archive's SHA-256, and extracts `engine/hvf`, two Vulkan layer files, `frag_outputs.c` and `frag_outputs.h`, and the upstream licence and notice. It applies every patch in [patches](patches) and builds with `cargo --locked`. No Avo host app or `avo_kit` submodule is part of the build.

[collect-avo-licenses.py](collect-avo-licenses.py) uses the selected Cargo dependency tree and the installed Rust toolchain to populate `build/Engine/licenses`. Review its `INDEX.txt` for the exact sources. The Rust report can include notices from files outside this architecture.

To use a saved copy of the Avo archive and a full Cargo cache, run

```sh
CARGO_NET_OFFLINE=true Tools/Engine/build-avo-vmm.sh /path/to/avo.tar.gz
```

### Build the developer engine

Use the developer engine to bring up a `userdebug` image, or one that is unsigned or signed with a test key. It keeps the serial console and the debug ramdisk overrides that the normal engine removes, and starts images without [checking them](#verified-boot).

```sh
Tools/Engine/build-avo-vmm.sh --dev
```

This applies the patches up to the first `harden` patch and writes `build/Engine/avo-vmm-dev` and `build/Engine/licenses-dev`. It leaves `avo-vmm` and `licenses` alone. Put `--dev` first when you combine it with an archive path or `--offline`.

The app accepts an engine file named `avo-vmm` or `avo-vmm-dev` and labels the second one **Developer engine**. Don't use it with your own apps or data.

### Build without crates.io

Use `--offline` when Cargo can't reach crates.io. It takes six crates from GitHub commits listed in [avo-vmm-crates.txt](avo-vmm-crates.txt). If GitHub is reachable, fetch them like this.

```sh
crates=/path/to/crate-archives
mkdir -p "$crates"
while read -r name repo _ commit _; do
    curl -fsS "https://codeload.github.com/$repo/tar.gz/$commit" \
        -o "$crates/$name.tar.gz" || break
done < Tools/Engine/avo-vmm-crates.txt

Tools/Engine/build-avo-vmm.sh --offline /path/to/avo.tar.gz "$crates"
```

`--offline` needs all of the following before it starts.

- The pinned Avo archive.
- A directory with the six `<name>.tar.gz` files.
- Cargo cache copies of bitflags 1.3.2, byteorder 1.5.0, libc 0.2.191, log 0.4.34 and stable_deref_trait 1.2.1.
- Cargo index entries for those five and for wasi, windows-link and windows-sys. macOS builds don't compile the last three.

The script checks each archive's SHA-256 and applies [avo-vmm-offline.patch](avo-vmm-offline.patch). That patch points Cargo at the six local sources, removes their registry checksums and drops smoltcp's unused `defmt?/alloc` feature entry. The hashes pin what GitHub served. They don't show that the sources match the crates.io packages. Cargo prints lint warnings from `managed` in this mode.

## Change the engine source

The patches in [patches](patches) are the source of our changes. Edit them through a Git tree, not by hand.

```sh
Tools/Engine/engine-source.sh checkout /path/to/engine-tree
cd /path/to/engine-tree/engine/hvf
```

`checkout` makes a throwaway repository outside this one. Its first commit is Avo at the pin, tagged `upstream`, and each patch is one commit after that. The tag `series` marks the last patch. Everyone who checks out the same patches gets the same commit hashes. Add a path to a saved Avo archive to skip the download.

Edit the Rust and commit it. To change an existing patch, make a fixup commit and fold it in.

```sh
git commit -a --fixup <commit>
git rebase --autosquash upstream
```

Run the tests with a short `TMPDIR`, because five of them open Unix sockets. To test the developer engine, first check out the last commit before the `harden` commits.

```sh
mkdir -p /tmp/avo
AVO_VMM_MUTE=1 TMPDIR=/tmp/avo cargo test --locked
```

#### Tests that need the hypervisor

Five tests run a small guest. They need Hypervisor.framework, which virtual Macs such as hosted CI runners may not give them. All five are in modules named `hypervisor_tests`, and no other test needs it. Leave them out like this.

```sh
AVO_VMM_MUTE=1 TMPDIR=/tmp/avo cargo test --locked -- --skip hypervisor_tests
```

Don't add `--exact`. The filter would then match nothing, and all five would run. Put a new test that makes a VM in a `hypervisor_tests` module too.

| Module | Tests | What they check |
| --- | --- | --- |
| `machine::hypervisor_tests` in `avo-vmm` | 4 | Pausing virtual CPUs, their clusters, and memory that goes back to the Mac |
| `hypervisor_tests` in `probe/tests/tiny_guest.rs` | 1 | MMIO and PSCI exits |

The three ignored tests are a separate matter. See [Test status](#test-status).

Then go back to the `engine` branch and write the patches from the project root.

```sh
Tools/Engine/engine-source.sh export /path/to/engine-tree
```

`export` replaces the files in `patches`. With no edits it writes the same bytes. Review the result with `git diff` and commit it here.

- Keep one concern per commit. The first line becomes the file name.
- Start the first line with `harden` if the developer engine must not have the change, and keep those commits last. `export` refuses any other order.
- `export` also refuses uncommitted files, merge commits and a tree made from another Avo pin.
- If someone else changed the patches after your checkout, `export` stops so it can't undo their work. Make a new tree and run `git -C old-tree diff series HEAD | git -C new-tree apply`, then commit there.

When patch files conflict in a merge, take one side and redo the other change in a new tree. To move to a newer Avo commit, update the pin in [avo-source.sh](avo-source.sh) and check out a tree. If a patch no longer applies, `checkout` leaves the tree for you to resolve with `git am --continue`.

## Build the renderer

You need full Xcode, CMake and Ninja.

```sh
Tools/Engine/build-renderer.sh
```

For saved sources, set `RENDERER_ARCHIVES` to an **absolute** directory path. Name each file `<full commit>.tgz`. The script then reads archives from there and checks the same hashes.

```sh
RENDERER_ARCHIVES=/path/to/renderer-archives Tools/Engine/build-renderer.sh
```

[renderer.sources](renderer.sources) holds the full commit and SHA-256 for every archive.

| Source | Pin | Use |
| --- | --- | --- |
| gfxstream | `ec3143b4ac34` | Renderer backend |
| Vulkan-Headers | `c46850864f46` | Headers for the loader |
| Vulkan-Loader | `f866657ff687` | `libvulkan.dylib`, version 1.4.365 |
| MoltenVK | `458870543b9b` | Vulkan on Metal, version 1.4.0 |
| Avo | `8758854f168b` | The original of patch 0001, and notices |
| cereal, SPIRV-Cross, SPIRV-Tools, SPIRV-Headers, a second Vulkan-Headers | See `renderer.sources` | MoltenVK dependencies |

The script also checks each MoltenVK dependency against the revision MoltenVK records for it.

It applies the patches in [renderer-patches](renderer-patches) to gfxstream in order.

| Patch | Change |
| --- | --- |
| 0001 | Avo's fix that hides linear ASTC sampling from the guest. Each build applies Avo's own file to a second copy of gfxstream and stops unless both copies come out the same. |
| 0002 | Surface copies. The GPU writes a scanout into an IOSurface that a window's process shows. See [Surface copies](#surface-copies). |
| 0003 | `surface_copy_test`, which checks 0002 with no guest and no window. |
| 0004 | The vsync thread sleeps while it has no tasks. It woke 60 times a second for nothing. |
| 0005 | A decoder thread that waits for another thread's command sleeps. On arm64 it spun and held a core. |

With patch 0001 alone the script builds the same three libraries, byte for byte, as it did when it applied Avo's file directly.

### Tests in the build

After signing the libraries, the script compiles `surface_copy_test` and `sequence_number_test` from the patched source and runs them against the new renderer. They use this Mac's GPU. They open no window and start no guest. If one fails, the script stops and `build/Renderer` stays as it was. The test programs are not installed.

Set `RENDERER_SKIP_TESTS=1` on a Mac whose GPU the tests can't use.

`surface_copy_test` also times a 2560 × 1440 frame against `transfer_read_iov`, the read back the engine uses today. These are the medians of two builds on an M3 Pro that was busy with other work.

| Per frame | Surface copy | `transfer_read_iov` |
| --- | --- | --- |
| The call returns after | 0.02 ms | 1.0 to 1.1 ms |
| The GPU has finished after | 0.46 to 0.47 ms | 1.0 to 1.1 ms |
| CPU time on all threads | 0.07 to 0.08 ms | 0.71 to 0.72 ms |
| GPU time | 0.40 to 0.41 ms | 0.32 to 0.36 ms |

Four pools copied at once finished in 1.2 ms, and in 1.4 ms at the 95th percentile. The GPU time is what the kernel's graphics driver accounts to the process.

Run with `--idle 10`, the same program counts the wakeups of a renderer that has no guest. Before patch 0004 it measured 60.7 a second and 0.7 ms of CPU a second. After it, 0.6 and 0.02 ms. Patch 0005 changes nothing for a renderer without a guest. In a loop outside the renderer, a decoder left waiting for half a second used 510 ms of CPU before and 0.8 ms after.

### Licence files

The script copies licences, notices, source headers and an index into `build/Renderer/licenses/`. The index records the source pins and the scope of the Avo change, and lists every patch with the files it changes. `copyright-holders.txt` lists the copyright lines found in the gfxstream, loader, MoltenVK, SPIRV-Cross and SPIRV-Tools source trees, including some files the macOS build skips. It picks up the lines of the files our patches add. `source-notices.txt` includes comments that credit Wine and ANGLE without naming a licence. Some upstream SGI notices lack first-publication dates. When changing a pin, check the actual library inputs again and update the hash, `Pkg.BuildId` and the notice list in [build-renderer.sh](build-renderer.sh). The script ends `Pkg.BuildId` with a checksum of the patches.

## Change the renderer source

The patches in [renderer-patches](renderer-patches) are the source of our changes to gfxstream. Edit them through a Git tree, not by hand.

```sh
Tools/Engine/renderer-source.sh checkout /path/to/renderer-tree
cd /path/to/renderer-tree
```

`checkout` makes a throwaway repository outside this one. Its first commit is gfxstream at the pin, tagged `upstream`, and each patch is one commit after that. The tag `series` marks the last patch. Everyone who checks out the same patches gets the same commit hashes. With `RENDERER_ARCHIVES` set, `checkout` reads the saved gfxstream archive.

Build the backend in the tree and test it with the Vulkan loader and MoltenVK of an existing `build/Renderer`. The first build takes about half a minute on an M3 Pro. Later ones take seconds.

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DBUILD_STANDALONE=ON -DDEPENDENCY_RESOLUTION=AOSP \
    -DCMAKE_CXX_FLAGS=-Wno-error=deprecated-declarations \
    -DCMAKE_OBJCXX_FLAGS=-Wno-error=deprecated-declarations
cmake --build build --target gfxstream_backend
xcrun clang++ -std=c++17 -O2 -I host/include host/tests/surface_copy_test.cpp \
    -framework IOSurface -framework IOKit -framework CoreFoundation -o build/surface_copy_test
build/surface_copy_test /path/to/android-player/build/Renderer build/libgfxstream_backend.dylib
```

Edit the source and commit it. To change an existing patch, make a fixup commit and fold it in.

```sh
git commit -a --fixup <commit>
git rebase --autosquash upstream
```

Then write the patches from the project root.

```sh
Tools/Engine/renderer-source.sh export /path/to/renderer-tree
```

`export` replaces the files in `renderer-patches`. With no edits it writes the same bytes. Review the result with `git diff` and commit it here.

- Keep one concern per commit. The first line becomes the file name.
- Keep Avo's commit first and unchanged. `export` refuses another first commit, and the build compares the patch with Avo's file.
- `export` also refuses uncommitted files, merge commits and a tree made from another gfxstream pin.
- If someone else changed the patches after your checkout, `export` stops so it can't undo their work. Make a new tree and run `git -C old-tree diff series HEAD | git -C new-tree apply`, then commit there.
- After changing `host/vulkan/surface_copy.vert` or `surface_copy.frag`, run `scripts/generate-surface-copy-shader-headers.sh` in the tree and commit the header with the shader. It needs `glslang` in `PATH`. The header in the series came from glslang 16.0.0.

To move to a newer gfxstream commit, update the pin in [renderer.sources](renderer.sources) and check out a tree. If a patch no longer applies, `checkout` leaves the tree for you to resolve with `git am --continue`.

## Surface copies

Patch 0002 adds four entry points to `libgfxstream_backend.dylib`. With them the engine can keep three IOSurfaces for a window and have the GPU write each frame into one, so no pixel passes through the CPU. The engine does not call them yet. This section is for whoever wires them in. The full contract is in `host/include/gfxstream/virtio-gpu-gfxstream-renderer-surfaces.h` of the patched source.

```c
uint32_t stream_renderer_surface_version(void);  /* 1 */
int stream_renderer_surface_pool_create(uint32_t width, uint32_t height, IOSurfaceRef *surfaces,
                                        uint32_t *bytes_per_row, uint64_t *pool);
int stream_renderer_surface_copy(const struct stream_renderer_surface_copy *copy);
int stream_renderer_surface_pool_destroy(uint64_t pool);

typedef void (*stream_renderer_surface_done)(void *user_data, uint64_t pool, uint32_t slot,
                                             uint64_t tag, int status);

struct stream_renderer_surface_copy {  /* 56 bytes, no padding */
    uint64_t pool;
    uint64_t tag;        /* handed back to done */
    stream_renderer_surface_done done;
    void *user_data;
    uint32_t slot;       /* 0 to 2 */
    uint32_t resource;   /* the virtio-gpu resource id */
    uint32_t x, y;       /* the source pixel that lands on the slot's top-left */
    uint32_t flags;      /* 1 reverses the row order */
    uint32_t reserved;   /* 0 */
};
```

Each function returns 0 or a negative errno. Look the symbols up the way `Readback::find` looks up Avo's pair. Stay on the frame ring when one is missing or the version is not 1.

### Call order

1. A window sends `surface-enable`. Its scanout must show a renderer resource of virtio format 1, 2, 67 or 134. Call `pool_create` with the size of the scanout rectangle and three null entries. The renderer fills in three surfaces, each with a reference that is yours to release, and their bytes per row.
2. Pass the surfaces to `player_broker_send` and announce the pool with that bytes per row. IOSurface rounds a row up to 64 bytes, so a row of 720 pixels has 2944 bytes, not 2880.
3. After `surface-accept`, on each flush of the scanout's resource, take a slot that your own list holds as free and call `surface_copy` with the resource id, the rectangle's origin and the frame's sequence as the tag. With no free slot, make no call. Keep the newest flush and copy it when a slot comes back.
4. `done` runs on a renderer thread. Post its values to the render thread and return. On status 0, publish the frame as its sequence and slot. Leave the slot alone until the window releases that exact pool, sequence and slot.
5. For `surface-refresh`, copy the scanout's current resource again into a free slot with a higher sequence. It needs no new guest frame.
6. To retire a pool, stop starting copies into it, call `pool_destroy`, release your surface references and announce a new pool under a new UUID. Do this when the scanout changes size, on guest reset, when the window's lease ends and on `surface-fallback`.

### Rules

- Any thread may call the four functions at any time after `stream_renderer_init`, also while the render thread is inside another renderer call. They take the Vulkan emulation's lock and never touch the frontend, which has no lock. Every other entry point stays on the render thread.
- `done` runs on one thread the renderer owns, once for each accepted copy, in the order the copies were accepted, and never inside `surface_copy`. It may start a copy. It must not call `pool_destroy`, which returns `-EDEADLK` there. Later reports wait behind it, so keep it short.
- The guest may unref a resource, or reuse its id at another size, as soon as `surface_copy` has returned. The renderer finishes the copy before it frees the image, and the engine holds nothing for it.
- `pool_destroy` waits until every copy into the pool has reported and its `done` has returned. That takes about half a millisecond when a copy is in flight. Afterwards no `done` names the pool, and its `user_data` may go. The window's process keeps the surfaces it received alive by itself.
- Pool ids are never used twice. A copy or a destroy for a retired pool returns `-ENOENT` and changes nothing.
- The renderer writes a slot only inside a copy the engine asked for, and refuses a second copy into a slot whose first has not reported. It knows nothing about leases. Only the engine's own list keeps a slot that a window still reads from being written.
- A slot gets the rows in the order `transfer_read_iov` gives them, top row first, as BGRA bytes with the guest's values unchanged and alpha 255. The engine's red and blue swap for dumb buffers has no part in this.

### Results

| Result | Meaning | What the engine does |
| --- | --- | --- |
| `pool_create` gives `-ENOTSUP` | No Vulkan renderer, or one without `VK_EXT_metal_objects` | Uses the frame ring for the session |
| `pool_create` gives `-EIO` | Vulkan or Metal refused | Uses the ring for this window |
| `surface_copy` gives `-ENOENT` | The guest already freed the resource, or the pool is retired | Skips the frame |
| `surface_copy` gives `-EBUSY` | The slot's last copy has not reported | Skips the frame. Its slot list is wrong |
| `surface_copy` gives `-ERANGE` | The rectangle no longer lies inside the resource | Retires the pool and makes one at the new size |
| `surface_copy` gives `-ENOTSUP` | The resource is not 8-bit RGBA or BGRA | Uses the ring for this scanout |
| `surface_copy` gives `-EIO`, or `done` reports a status other than 0 | The GPU failed or never answered. The pool takes no more copies | Does not publish the slot. Retires the pool and announces a ring layout |

On a guest reset the engine's purge unrefs every resource. A copy in flight finishes first, so the purge needs no wait of its own. Destroy the pools after it, and make new ones under new UUIDs when the next boot's windows ask.

No guest has used these entry points yet. The tests fill color buffers through `transfer_write_iov`. They show the copy itself and its lifetime rules, not that a frame Android drew is complete when the engine starts the copy. The engine starts it on the same flush that triggers a read back today.

## Outputs and app settings

Build the app with `Tools/build-macos.sh`. Open **Android Runtime**, keep the connection on **Local engine**, then choose these.

| App setting | Choose |
| --- | --- |
| Engine | `build/Engine/avo-vmm`, or `avo-vmm-dev` for development images. The app does not pass `--avb-key` yet, and `avo-vmm` starts nothing without it |
| GPU renderer | The `build/Renderer` folder, or nothing for software rendering |
| Android images | Your own image folder |

The renderer folder holds `lib64/`, `licenses/` and `source.properties`. The renderer script replaces an existing `build/Renderer` only if it recognises it as its own.

## Bring your own image

The scripts don't supply Android. Follow [the image guide](../../Android/Image/README.md) to build an ARM64 Cuttlefish `user` image with `EmulatteGuestService`. That image has not been built or booted yet.

The app requires these files to be present and non-empty in the image folder.

```text
boot.img          init_boot.img            vendor_boot.img
super.img         userdata.img             vbmeta.img
vbmeta_system.img vbmeta_system_dlkm.img   vbmeta_vendor_dlkm.img
```

Run [the image verifier](../../Android/Image/verify-images.md) before choosing the folder. The app checks that the files exist and have content. It can't authenticate an image. Google apps and Google service packages are not supplied.

## Changes to engine behaviour

Both engines have these changes.

- When the parent process exits or the engine gets `SIGTERM`, it asks `EmulatteGuestService` to shut Android down over vsock port 5701. The engine allows 30 seconds after parent exit or 10 seconds after `SIGTERM` and exits with status 1 if Android stays up. It tries to reach the service every 500 ms and sends one request, even if both happen. From then on it refuses `pause`. A normal Stop waits for the guest unless the user confirms a forced stop.
- `--data-size-gib` creates a sparse data disk. The engine checks the writable disks as one set and rejects malformed sparse images.
- A display change that arrives while the guest acknowledges an earlier one is signalled again.
- Android apps can't reach servers on the Mac's `127.0.0.1`. See [Access to the Mac's own servers](#access-to-the-macs-own-servers).
- A guest flush syncs only the partitions written since the last one. Before, it synced all seven writable partitions. Each sync is still an `F_FULLFSYNC` that finishes before the guest gets its answer.
- The engine skips the frames of a display that nobody watches. When a subscriber comes, it publishes the current picture at once.
- It publishes a ring frame only if its pixels changed. Android presents every display when any of them draws, so an idle window would otherwise get as many frames as the busiest one. The engine still reads each of them back to compare.
- With a GPU renderer, a window can get its frames in IOSurfaces instead of the shared memory ring. See [Frames in IOSurfaces](#frames-in-iosurfaces).
- Turning the microphone on opens it for a recording that is already running.
- With `--cameras`, each camera tells Android which way it looks. Android's camera provider crashes on a camera that doesn't. A camera left out of `--cameras` answers too, because the provider asks it before it skips it.
- An instance stays in the boot state it was made in. Android ties the keys of its data to that state, so the engine refuses to start the disks in another one. See [Exit codes](#exit-codes).
- `--instance` and `--runtime` must be real folders that belong to you with mode 0700. The engine creates missing ones that way and refuses others. New disk files get mode 0600.
- The first log line and `--version` name the variant.

The `harden` patches make these changes. The developer engine doesn't have them.

| | `avo-vmm` | `avo-vmm-dev` |
| --- | --- | --- |
| `--version` | `avo-vmm 0.1.0 release` | `avo-vmm 0.1.0 developer` |
| First log line | `[vmm] avo-vmm 0.1.0 release` | `[vmm] avo-vmm 0.1.0 developer` |
| Images | Only signed ones. See [Verified boot](#verified-boot) | Any |
| Boot state Android sees | Green and locked | Orange and unlocked |
| `super` and `vbmeta` in the guest | Read-only | Writable |
| SELinux in the boot configuration | Enforcing | Permissive |
| Serial console | Off | On, through `console.sock` and `console.log` |
| Shutdown after parent exit or `SIGTERM` | Guest service | Guest service and `su 0 reboot -p` on the console |
| `--properties` | Rejected | Added to the ramdisk as `adb_debug.prop` with `force_debuggable` |
| EGL and shader cache settings with a GPU renderer | From the image | Added to the ramdisk the same way |

Both engines write the kernel log to `kernel.log`.

The vsock shutdown request depends on the guest service running, which starts after the first user unlocks. During startup the Mac retries the first app list request, allowing ten seconds per attempt. There is no overall boot deadline.

### Verified boot

`avo-vmm` starts an image only if everything leads back to one public key. It does a bootloader's half of Android Verified Boot, in `avb.rs`. Pass the key with `--avb-key FILE`, in the format that `avbtool extract_public_key` writes. There is no built-in key and no way to turn the check off. Without the flag the engine refuses to start.

| Image | Who checks it |
| --- | --- |
| `vbmeta` | The engine, against the key. Its flags must be zero |
| `vbmeta_system`, `vbmeta_system_dlkm`, `vbmeta_vendor_dlkm`, and the ones inside `boot` and `init_boot` | The engine, against the key that `vbmeta` names for each |
| `boot`, `init_boot`, `vendor_boot` | The engine, against their signed hashes. It runs the bytes it checked and drops anything after them |
| `system_other`, which is slot B's system in `super` | The engine, against the key and its signed hash tree, at every start |
| All other partitions in `super` | Android's dm-verity, as it reads them |

Every signature must be RSA with 2048, 4096 or 8192 bits and SHA-256 or SHA-512. The engine refuses a chained image that is missing, and `boot`, `init_boot` or `vendor_boot` if no signature covers it.

Android copies compiled app code out of `system_other` on its first boot and mounts it without dm-verity. The stock image leaves it unsigned, so `avo-vmm` refuses stock, also with the published test key. [release.py](../../Android/Image/release/README.md) signs it. An image without a `system_other` can start.

The engine keeps the highest rollback index of each image in `avb.rollback` under `--instance`, which the guest can't reach. It raises them once Android's userspace runs, and refuses an image with a lower one.

Android gets `verifiedbootstate=green`, `vbmeta.device_state=locked`, `vbmeta.public_key_digest`, the vbmeta size and digest, and `veritymode=enforcing`. When dm-verity finds a changed block, Android restarts. The engine then exits instead of starting it again, because the block would still be changed.

Three things have no check. The partition table in `super` is unsigned, as on any Android device. So is the `userdata.img` template, which `--data-size-gib` avoids. And whoever can write to `--instance` can delete `avb.rollback`.

An Android image has not booted this way yet.

### Exit codes

These two are ours. The last line on standard error starts with `error:`.

| Code | Line | Meaning |
| --- | --- | --- |
| 78 | `error: verified boot: <partition>: <word>: <reason>` | The image did not pass. Only `avo-vmm` does this. Nothing ran, except when dm-verity found the damage |
| 79 | `error: <instance>: <reason>` | The disks were made in another boot state or with another key. They are unchanged. The same code covers a `bootconfig.txt` the engine cannot read. Start with a new instance, or with the engine and image they were made with |

The word is for programs and stays the same. The reason is for people and can change.

| Word | Meaning |
| --- | --- |
| `no-key` | `--avb-key` is missing, or its file is not a public key |
| `missing` | An image is not there, or holds no verified boot data |
| `malformed` | The verified boot data makes no sense, or needs a newer version |
| `unsigned` | No signature covers the image |
| `key` | Another key signed it |
| `signature` | The signed data changed |
| `flags` | The image turns verification off |
| `hash` | The contents changed |
| `rollback` | It is older than an image this instance ran, or `avb.rollback` is damaged |

### Access to the Mac's own servers

Android sees the Mac at `10.0.2.2`. Upstream connects that address to the Mac's `127.0.0.1`, so any app with internet permission can reach a local database or development server. This engine refuses those connections by default. TCP gets a reset, UDP is dropped, and the log names each refused port at most once a minute.

Pass `--allow-host-loopback` to get the upstream behaviour back. The app has no setting for it. DNS through `10.0.2.3` and ping work either way.

This covers only servers that listen on `127.0.0.1`. An app can still reach a server that listens on all of the Mac's network addresses, as another device on your network could.

### Flags and control commands we added

| Flag | Default | Effect |
| --- | --- | --- |
| `--avb-key FILE` | None. `avo-vmm` needs it, and `avo-vmm-dev` doesn't know it | The public key that must have signed the images. See [Verified boot](#verified-boot) |
| `--data-size-gib N` | The image's `userdata.img` | Creates a blank data disk of `N` GiB on first use |
| `--allow-host-loopback` | Off | Lets Android reach the Mac's `127.0.0.1` at `10.0.2.2` |
| `--return-free-memory` | Off | Gives memory that Android has free back to the Mac. See [Free memory](#free-memory) |
| `--support-dir DIR` | `~/Library/Application Support/Emulatte` | The folder whose `Displays` holds the windows' lease files. See [Frames in IOSurfaces](#frames-in-iosurfaces) |
| `--version` | | Prints the version and the variant, then exits |
| `--features` | | Prints what the engine supports, then exits. See [Ask what the engine supports](#ask-what-the-engine-supports) |

`control.sock` takes one command per line and answers `ok` or `error <message>`. These are ours.

| Command | Effect |
| --- | --- |
| `subscribe 3 5` | Turns the connection into an event stream with frames from displays 3 and 5 only |
| `subscribe none` | The same without any frames. All other events still arrive |
| `subscribe` | Frames from every display, as before |
| `stats` | Answers `ok` and one line of counters |
| `features` | Answers `ok` and what the engine supports, as words on one line |
| `surface-enable`, `surface-accept`, `surface-release`, `surface-refresh`, `surface-fallback` | The window's side of [Frames in IOSurfaces](#frames-in-iosurfaces) |
| `motion <ax> <ay> <az> <gx> <gy> <gz> <mx> <my> <mz>` | Sets the accelerometer in m/s², the gyroscope in rad/s and the magnetometer in µT |
| `motion off` | Returns to a phone standing upright and still, the default |

The engine reads back every display while a plain `subscribe` is open. The app uses that form today, so it needs to name its displays before skipped frames save it anything.

`motion` uses Android's device axes and clamps each value to its sensor's range. New values reach Android at once, at most every 10 ms, and the guest repeats the latest to each app at the rate that app asked for.

`stats` counts from the start of the engine process.

| Key | Meaning |
| --- | --- |
| `cpu0.mmio`, `.hvc`, `.wfi`, `.vtimer`, `.sysreg`, `.canceled`, `.smc`, `.skipped` | Exits of each virtual CPU by reason |
| `mmio.console2.notify` and others | Where the MMIO exits went, by device and register group |
| `display1.published` | Frames put in shared memory |
| `display1.read` | Frames read back from the GPU. Always 0 with software rendering |
| `display1.skipped` | Frames nobody watched |
| `display1.unchanged` | Frames with the same pixels as the one before, which it did not publish |
| `display1.surfaces` | Frames put in IOSurfaces |
| `display1.held` | Times a frame waited because the window still had all three surfaces |
| `disk.flushes`, `disk.flush_us` | Flushes the guest asked for and their total time in microseconds |
| `disk.syncs` | Partitions those flushes synced |
| `net.tcp`, `net.udp` | Network flows open now |
| `memory.reports` | Times the guest named free memory, up to 32 blocks each. Stays 0 without `--return-free-memory`, or if the guest has not loaded its balloon driver |
| `memory.returned_mib` | How much went back to the Mac, all times together |

A display's keys appear once it has had a frame, and an `mmio` key once it has counted something. `console` numbers match `/dev/hvc`, so `console2` is logcat. `isr` counts one read per interrupt. `notify` counts how often Android told a device about new work. The others are `common` for setup, `config`, `memory` for unmapped GPU memory, and `mmio.uart`, `mmio.rtc`, `mmio.cpufreq` and `mmio.pci` outside the virtio devices.

### Ask what the engine supports

Turn an app feature on because the engine lists its word, not because of a version number. Once the engine runs, send `features` on `control.sock`. Before it starts, run `avo-vmm --features`, because an engine exits when it gets a flag it doesn't know. An older engine answers `error unknown command: features`, or prints its usage and exits with status 1. Treat both as an empty list.

| Word | What you can rely on |
| --- | --- |
| `camera-facing` | Cameras from `--cameras` tell Android which way they look. Without it, don't pass `--cameras` to an Android 17 image |
| `changed-frames` | A `frame` event means new pixels. An idle display sends none, so silence is not a stall. This is about the ring. A `surface` event can repeat the picture |
| `data-size` | `--data-size-gib` |
| `guest-shutdown` | `SIGTERM` and the end of the parent process ask Android's guest service to shut down |
| `live-microphone` | `microphone on` reaches a recording that is already running |
| `loopback-guard` | Android can't reach the Mac's `127.0.0.1` unless you pass `--allow-host-loopback` |
| `motion` | The `motion` command |
| `private-folders` | `--instance` and `--runtime` must be yours with mode 0700, or the engine refuses to start |
| `return-free-memory` | `--return-free-memory` |
| `stats` | The `stats` command |
| `subscribe-displays` | `subscribe` takes display numbers or `none` |
| `surfaces` | The `surface-` commands. The engine refuses `surface-enable` with software rendering, or with a renderer that has no surface copies |
| `verified-boot` | Only in `avo-vmm`. It needs `--avb-key` and starts only images signed with that key |

Apart from `verified-boot`, both variants list the same words. A word stays for as long as the feature works the same way. Add one to `features.rs` and to this table with each new feature that an app has to ask about.

### Frames in IOSurfaces

The engine is the producer of the protocol in [SurfaceProtocol.swift](../../Runtime/Engine/SurfaceProtocol.swift). Its code is `virtio/gpu/surfaces.rs`, which cites the numbered rules, and `virtio/gpu/surfaces/ffi.rs`, which holds every foreign call. It uses the renderer's [surface copies](#surface-copies).

A window sends `surface-enable`. The engine makes three surfaces of the size its display shows and offers them. Only the process at the other end of that control connection can fetch them, and only while it holds the lock on `Displays/<window>.lock` in the support folder. The engine reads that folder's path from `--support-dir` and never from a client. An offer nobody fetches within 4 seconds is withdrawn.

After `surface-accept`, each flush that used to cause a read back starts a GPU copy instead. The engine neither reads the display back nor writes its ring, and frees the ring's memory. Any other subscriber gets no `frame` events for that display meanwhile. `snapshot` still works.

The ring starts again, with a new layout and the current picture, in these cases.

| Case | What follows |
| --- | --- |
| `surface-fallback` | The window stays on the ring until it sends `surface-enable` again |
| The display changes size, the guest resets, or the display is unplugged and comes back | A new offer, and the ring until the window accepts it |
| The display shows something the renderer can't copy, such as a dumb buffer | The ring, and a new offer once it shows a picture again |
| A copy fails | A new offer if that pool had worked before. Otherwise the ring until the window asks again |
| The control connection closes | The ring, for whoever else watches |

An offer always comes after the ring's newest `frames` event, because a window that hears of a layout drops an offer it has not taken yet.

The engine can't tell whether a flush changed the picture without reading it back, so a window with surfaces gets every flush of its display. Android flushes every display whenever one of them draws.

CPU time of the engine per frame at 2560 × 1440 and 144 Hz, on an M3 Pro that was busy with other work. It is the median of 9 runs of 288 frames, with no guest, and leaves out what the same guest commands cost when nobody watches. The ring's share includes the comparison with the last frame.

| Displays drawing | Ring | IOSurfaces |
| --- | --- | --- |
| 1 | 1.78 ms | 0.54 ms |
| 4 | 0.88 ms | 0.22 ms |

This test needs a renderer and this Mac's GPU, so `cargo test` skips it. It drives the engine through its virtio queue and control socket and checks every pixel. Add `EMULATTE_SURFACE_PROBE` with the path of a built `SurfaceProbe` to include that as a consumer, an intruder and a consumer that is killed. `EMULATTE_SURFACE_TIMES=1` measures the table instead.

```sh
EMULATTE_RENDERER=/path/to/android-player/build/Renderer TMPDIR=/tmp/avo \
    cargo test --locked -p avo-vmm -- --ignored --nocapture surfaces_with_a_renderer
```

### Free memory

Without `--return-free-memory` the engine keeps every page Android has ever used, also after Android frees it. With it, Linux names its free blocks of 2 MiB and more a few seconds after they become free. The engine gives those to the Mac. Android can use them again at any time and finds zeros in them.

The guest has to load `virtio_balloon.ko`. The module is on the Android 17 image, in `/system_dlkm`, but nothing there loads it, so the flag has no effect until the image does. `memory.reports` in `stats` shows whether it works.

The engine unmaps a block from the VM, puts new memory in its place and maps that, all before it answers Linux. The new memory matters. If the engine only unmaps and maps a block again, or replaces a part of a larger piece of memory, the process's footprint falls but the Mac gets nothing. With the flag, guest memory is therefore made of separate 2 MiB pieces.

This is a 2 GiB test guest with the Android 17 kernel on an M3 Pro. It uses 1,200 MiB, frees it and stays idle for 30 seconds.

| | Flag off | Flag on |
| --- | --- | --- |
| Footprint at start | 285 MiB | 285 MiB |
| 1,200 MiB in use | 1,488 MiB | 1,489 MiB |
| 10 seconds after freeing it | 1,489 MiB | 326 MiB |
| 30 seconds after freeing it | 1,489 MiB | 307 MiB |
| Time to use 1,200 MiB again | 0.12 s | 0.67 to 0.74 s |

The last row is the price. Memory that went back has to come from the Mac again, and this Mac was short of memory at the time. Memory that Android holds as file cache is not free, and stays. Android 17 has not run with the flag yet.

The footprint of the engine, which Activity Monitor shows as its memory, can be larger than what it uses. macOS counts a page twice when both the guest and the engine have touched it, as with data read from the disk. In a test, 512 MiB of guest memory that the process then read counted as 1,026 MiB.

### Instance storage

Before the first start, choose **New data disk** in GiB. The app suggests 64 GiB and passes the choice as `--data-size-gib N`. The new file is sparse. Android formats it on first boot. A direct engine invocation without this option uses the original `userdata.img` template instead.

Emulatte keeps a private snapshot of the nine images and identifies the set by file contents. Selecting a new folder with identical files reopens the same instance. Selecting changed images creates another instance. Normal restarts use the snapshot even if the original folder moves.

The engine keeps `super.img`, `userdata.img`, `vbmeta.img`, `metadata.img`, `misc.img` and `frp.img` under `--instance`. It refuses separate `--userdata` or `--disks` paths. The `disks.manifest` file records the six sizes, `bootconfig.txt` the boot state and `avb.rollback` the [rollback indexes](#verified-boot). A missing or inconsistent set stops startup. Stop the VM before backing up the complete instance. Restore the whole directory together.

You can cancel the first start at any point. The engine prepares new disks in a `.emulatte-preparing-N` folder under `--instance`. If it stops before it writes `disks.manifest`, nothing has booted from those disks, and the next start clears them and begins again. It never clears anything next to a `disks.manifest` or `bootconfig.txt`, or a disk it did not make.

## Defaults and limits

The app starts with 4 virtual CPUs, 4096 MiB of memory, a 720 × 1280 display and software rendering. A new configuration uses the highest reported refresh rate among the Mac's screens, within the supported range. If no screen reports a rate, it starts at 60 Hz. The saved setting applies to all guest displays. The app passes `--no-microphone` to the engine.

| Setting | Accepted |
| --- | --- |
| Virtual CPUs | 1 to the hypervisor's maximum on this Mac |
| Memory | Up to this Mac's physical memory |
| Memory with a GPU renderer | Also at most 30,720 MiB |
| Display width and height | 64 to 8192 pixels each |
| Refresh rate | 24 to 240 Hz |

Display 0 belongs to Android System. Displays 1 to 15 each support ten touch contacts, with one keyboard and one gamepad across the VM. Android's multi-file EGL cache is 128 MiB. The engine's Mac GPU cache uses up to 2 GiB, a 512 MiB file limit and a 30-day retention period. Console logs rotate at 16 MiB. The hybrid vsock transport accepts up to 256 guest-initiated connections and uses a 256 KiB host receive buffer per connection. Darwin's Unix socket paths leave 103 bytes for the complete path before the terminating NUL.

## Signing

The engine gets an ad hoc signature with one entitlement, `com.apple.security.hypervisor`, from [Engine.entitlements](Engine.entitlements). It has no microphone entitlement, keeps library validation on by not requesting an exception, and has no hardened runtime. The script checks the signature and embedded entitlement before it installs the binary. Renderer libraries are signed ad hoc too.

These signatures are for local use. They are not a release or distribution clearance.

## Repeatability

Two clean `--offline` engine builds produced byte-identical output. So did two clean crates.io engine builds and two clean renderer builds. Each pair used the same toolchain. An `--offline` engine differs from a crates.io engine. Other toolchains and other Macs were not compared. The scripts pin sources but not Rust, Xcode, CMake or Ninja.

To keep local paths out of the binaries, the engine script remaps the Cargo home and temporary directory. It skips this if you set `RUSTC_WRAPPER`. The renderer script remaps its work directory for gfxstream only and sets no remap flags for the loader or MoltenVK.

## Test status

The engine's own tests pass for both engines, with 257 passed and 4 ignored for `avo-vmm`, and 247 passed and 3 ignored for `avo-vmm-dev`. Three ignored tests need the Mac's audio output, a Bluetooth controller and a [renderer](#frames-in-iosurfaces). The last one passes too. The fourth takes the stock Android 17 images in the folder `EMULATTE_STOCK_IMAGES`. It accepts them with the published test key up to `system_other`, refuses another key, a flipped bit in each image and a lower rollback index, and passes. Both engines booted a stock Android 17 image on an M3 Pro with an earlier version of these patches. Patches 0006 to 0020, 0025 and the later fixes in 0001, 0003 and 0005 have not run with Android yet.

An ARM64 Linux diagnostic booted the Android 17 r2 4 KiB kernel, version 6.18.32, with a test init program. On an M3 Pro it exchanged requests over virtio-vsock and registered keyboard, touch and controller events. Three KMS displays produced distinct red, green and blue pixels in the host frame rings with gfxstream. The surviving displays retained the expected colours after a resize and unplug. This exercises the display transport. Games still need testing.

The same kernel ran patches 0015 and 0017 with its own `virtio-media` and `virtio_balloon` drivers. The test program made the camera provider's calls and found the right direction on both cameras. For memory, three threads took and freed up to 300 MiB each for a minute while 9.9 GiB went back to the Mac. All pages held what was written, and all new ones were zero. [check.py](../../Tests/KernelGuest/README.md#check-the-cameras-and-returned-memory) repeats both checks.

The same guest, signed with a key made for the test, started twice with the built `avo-vmm`. The engine refused it without the key, unsigned, with one changed byte in `vbmeta`, `boot`, `init_boot`, `vendor_boot` or `vbmeta_system`, and with a changed `system_other` in the instance.

## Before sharing anything

Keep these builds local. Don't commit them, redistribute them or swap in Avo release binaries.

The [engine notice](../../ThirdParty/AvoEngine/README.md) explains the mixed licences. Avo's root licence covers the two Vulkan layer files under Apache 2.0. Avo's notice and Cargo manifests declare BSD 3-Clause for the engine crates, but the archive lacks the full BSD text and a separate engine copyright line. The packaged BSD text uses the standard SPDX wording and the copyright in Avo's notice. Confirm this attribution and review the dependency and renderer notices before distributing a binary.
