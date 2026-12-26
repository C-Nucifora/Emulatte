# Local engine and GPU renderer

These scripts build `avo-vmm` and an optional Metal renderer from pinned sources, for local development on an Apple Silicon Mac with macOS 15 or later. Run the commands from the project root in an arm64 shell.

Neither script downloads an Avo release binary or starts a VM.

## Build the engine

Use Xcode Command Line Tools, Python 3.9 or later and a current stable Rust toolchain. The toolchain needs its copyright report and the licence texts for its standard library dependencies. If you use rustup, run `rustup component add rust-src` to install the sources for the selected toolchain.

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

Run the tests with a short `TMPDIR`, because some of them open Unix sockets. To test the developer engine, first check out the last commit before the `harden` commits.

```sh
mkdir -p /tmp/avo
AVO_VMM_MUTE=1 TMPDIR=/tmp/avo cargo test --locked
```

#### Tests that need the hypervisor

Six tests run a small guest. They need Hypervisor.framework, which virtual Macs such as hosted CI runners may not give them. All six are in modules named `hypervisor_tests`, and no other test needs it. Leave them out like this.

```sh
AVO_VMM_MUTE=1 TMPDIR=/tmp/avo cargo test --locked -- --skip hypervisor_tests
```

Don't add `--exact`. The filter would then match nothing, and all six would run. Put a new test that makes a VM in a `hypervisor_tests` module too.

| Module | Tests | What they check |
| --- | --- | --- |
| `machine::hypervisor_tests` in `avo-vmm` | 5 | Pausing virtual CPUs, their clusters, memory that goes back to the Mac, and when a stop has to ask Android |
| `hypervisor_tests` in `probe/tests/tiny_guest.rs` | 1 | MMIO and PSCI exits |

The ignored tests are a separate matter. See [Test status](#test-status).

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
| 0006 | Draw counts. The renderer numbers every write to a color buffer, so the engine can tell a buffer that was drawn to from one that was only shown again. See [Draw counts](#draw-counts). |
| 0007 | `draw_count_test`, which stands in for a guest's Vulkan driver to check 0006, and the count checks in `surface_copy_test`. |

The separate [MoltenVK patch](moltenvk-patches) excludes a DXTn CPU decoder and two Metal decompression kernels on Apple silicon running macOS 15 or later. MoltenVK already uses native 3D compressed textures on this target. Metal still determines which BC formats the GPU supports. See the [Wine credit](../../Docs/Licences.md) for the source history.

### Tests in the build

After signing the libraries, the script checks the MoltenVK symbols and embedded shader source for the excluded decoder. It runs four tests against the new renderer. The tests use this Mac's GPU, open no window and start no guest. If one fails, the script stops and `build/Renderer` stays as it was. The test programs stay out of the app.

[`bc_3d_test`](../../Tests/Renderer/bc_3d_test.cpp) reports BC, ETC2 and EAC format support. It asks Metal and Vulkan about BC compression on the same GPU and fails if they disagree. If Metal supports BC, the test requires at least one 3D BC1, BC2 or BC3 format to copy to the GPU and back. It checks two mip levels and the padding between rows and slices for each supported format. Compare its output on the same Mac before and after changing MoltenVK.

The gfxstream patches supply `sequence_number_test`, `surface_copy_test` and `draw_count_test`.

`surface_copy_test` loads the library the way the engine does. `draw_count_test` can't. It stands in for a guest's Vulkan driver, and the library exports nothing that reaches the decoder those commands go to. CMake links it with the code the library was made from, and it takes the Vulkan loader and MoltenVK from the new renderer.

Set `RENDERER_SKIP_TESTS=1` on a Mac whose GPU the tests can't use. The library checks still run.

`surface_copy_test` also times a 2560 × 1440 frame against `transfer_read_iov`, the read back behind the engine's frame ring. These are the medians of two builds on an M3 Pro that was busy with other work.

| Per frame | Surface copy | `transfer_read_iov` |
| --- | --- | --- |
| The call returns after | 0.02 ms | 1.0 to 1.1 ms |
| The GPU has finished after | 0.46 to 0.47 ms | 1.0 to 1.1 ms |
| CPU time on all threads | 0.07 to 0.08 ms | 0.71 to 0.72 ms |
| GPU time | 0.40 to 0.41 ms | 0.32 to 0.36 ms |

Four pools copied at once finished in 1.2 ms, and in 1.4 ms at the 95th percentile. The GPU time is what the kernel's graphics driver accounts to the process.

Run with `--idle 10`, the same program counts the wakeups of a renderer that has no guest. Before patch 0004 it measured 60.7 a second and 0.7 ms of CPU a second. After it, 0.6 and 0.02 ms. Patch 0005 changes nothing for a renderer without a guest. In a loop outside the renderer, a decoder left waiting for half a second used 510 ms of CPU before and 0.8 ms after.

### Licence files

The script copies licences, notices, source headers and an index into `build/Renderer/licenses/`. The index records the source pins and the scope of the Avo change, and lists every patch with the files it changes. `copyright-holders.txt` lists the copyright lines found in the gfxstream, loader, MoltenVK, SPIRV-Cross and SPIRV-Tools source trees, including some files the macOS build skips. It picks up the lines of the files our patches add. `source-notices.txt` includes comments that credit Wine and ANGLE without naming a licence. Some upstream SGI notices lack first-publication dates. When changing a pin, check the actual library inputs again and update the hash, `Pkg.BuildId` and the notice list in [build-renderer.sh](build-renderer.sh). The last two fields of `Pkg.BuildId` are checksums of the MoltenVK and gfxstream patch series, in that order. Packaging checks both fields and the two patch lists in the index.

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
build/surface_copy_test /path/to/Emulatte/build/Renderer build/libgfxstream_backend.dylib
cmake --build build --target draw_count_test
build/draw_count_test /path/to/Emulatte/build/Renderer
```

`draw_count_test` contains the tree's renderer code and takes only `lib64/vulkan` from that folder.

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

Patch 0002 adds four entry points to `libgfxstream_backend.dylib`, and patch 0006 a fifth. With the first four the engine keeps three IOSurfaces for a window and has the GPU write each frame into one, so no pixel passes through the CPU. [Frames in IOSurfaces](#frames-in-iosurfaces) describes the engine's side. The fifth is the [draw count](#draw-counts), which the engine does not read yet. The full contract is in `host/include/gfxstream/virtio-gpu-gfxstream-renderer-surfaces.h` of the patched source.

```c
uint32_t stream_renderer_surface_version(void);  /* 2 */
int stream_renderer_surface_pool_create(uint32_t width, uint32_t height, IOSurfaceRef *surfaces,
                                        uint32_t *bytes_per_row, uint64_t *pool);
int stream_renderer_surface_copy(const struct stream_renderer_surface_copy *copy);
int stream_renderer_surface_pool_destroy(uint64_t pool);
int stream_renderer_surface_draw_count(uint32_t resource, uint64_t *count);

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

Each function returns 0 or a negative errno. Version 1 has the first four. Version 2 adds the draw count and changes nothing else, so an engine that only copies can use either. An engine stays on the frame ring when a function it needs is missing or the version is one it does not know.

### Call order

1. A window sends `surface-enable`. Its scanout must show a renderer resource of virtio format 1, 2, 67 or 134. Call `pool_create` with the size of the scanout rectangle and three null entries. The renderer fills in three surfaces, each with a reference that is yours to release, and their bytes per row.
2. Pass the surfaces to `player_broker_send` and announce the pool with that bytes per row. IOSurface rounds a row up to 64 bytes, so a row of 720 pixels has 2944 bytes, not 2880.
3. After `surface-accept`, on each flush of the scanout's resource, take a slot that your own list holds as free and call `surface_copy` with the resource id, the rectangle's origin and the frame's sequence as the tag. With no free slot, make no call. Keep the newest flush and copy it when a slot comes back.
4. `done` runs on a renderer thread. Post its values to the render thread and return. On status 0, publish the frame as its sequence and slot. Leave the slot alone until the window releases that exact pool, sequence and slot.
5. For `surface-refresh`, copy the scanout's current resource again into a free slot with a higher sequence. It needs no new guest frame.
6. To retire a pool, stop starting copies into it, call `pool_destroy`, release your surface references and announce a new pool under a new UUID. Do this when the scanout changes size, on guest reset, when the window's lease ends and on `surface-fallback`.

### Rules

- Any thread may call the five functions at any time after `stream_renderer_init`, also while the render thread is inside another renderer call. The copies take the Vulkan emulation's lock and the count takes a small lock of its own. None of them touches the frontend, which has no lock. Every other entry point stays on the render thread.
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

### Draw counts

With surfaces the engine reads no pixels, so it can't see whether a flush brought a new picture. `stream_renderer_surface_draw_count` tells it what the renderer knows. The engine does not call it yet.

The renderer numbers every write to a color buffer, in one sequence for all of them. The call gives the number of the resource's newest write. The same number from two calls means that nothing the renderer saw wrote to the resource in between. Compare for equality only. Numbers start at 1 and none is given twice, so a resource id that the guest frees and uses again never repeats one.

These move the number.

- The renderer makes the buffer.
- `transfer_write_iov` writes it.
- The host composes into it.
- The guest presents it as a swapchain image.
- The guest submits command buffers that name its image as an attachment of a render pass or of a dynamic rendering, as the target of a copy, blit, clear or resolve, or in a barrier whose old or new layout allows writing.

A surface copy, a read back and a flush leave it alone.

The renderer does not see a write through memory that the guest has mapped, or what a shader stores in an image that its submission names in none of those ways. Drawing through host GLES is not counted. The engine runs the renderer on Vulkan alone.

A submission moves the number twice, before the GPU gets the commands and after. So the guest can't see its drawing finish while the old number still stands, and a frame it flushes after waiting for the drawing has a number that no earlier call gave. Read the number first and start the copy second. A draw that lands in between then shows as a new number at the next flush, and the engine publishes once too often instead of once too few.

The call takes a small lock of its own and waits for no GPU work. In four builds `surface_copy_test` measured a mean of 23 to 41 ns for it while another thread read 2560 × 1440 frames back. The slowest of 80,000 calls took 79 µs, on an M3 Pro that was busy with other work.

| Result | Meaning |
| --- | --- |
| `-ENOENT` | No color buffer has this id. The guest freed the resource, or the resource has none, as a blob has none. Take the flush as a new picture |
| `-ENOTSUP` | No Vulkan renderer |
| `-EINVAL` | `count` is null |

#### What a count can't tell

A count belongs to one buffer, and Android shows a display from a queue of buffers. SurfaceFlinger presents every display whenever any of them draws, and each time it takes the display's next buffer. The composer service flushes that buffer whether it was drawn to or not. This is how the Android 17 sources of SurfaceFlinger, the goldfish composer service and the kernel's virtio-gpu driver read.

- After a change, the next presents draw the same picture again, once into each of the display's other buffers. Those flushes bring new numbers and old pixels.
- After that, SurfaceFlinger finds the picture already in the buffer and presents it without drawing. Those flushes bring old numbers. But the buffer is not the one the window shows, so its number alone does not say that the two hold the same picture.
- A buffer that was not drawn to can bring a different picture. When the screen returns to a state that the next buffer still holds, SurfaceFlinger presents that buffer as it is. Three states that repeat in a loop on a display with three buffers do this on every frame.

So a number that did not move must not be read as a picture that did not change. It says that this buffer holds what it held when the engine last looked at it. That is enough to trade the ring's comparison of every frame for one comparison per buffer.

For each display, keep the resource and number of the frame the window shows, and a list of the pairs known to hold that picture. On a flush:

1. Read the number of the flushed resource.
2. If the pair is on the list, drop the flush.
3. If this resource was flushed with this number before and is not on the list, compare its pixels with the shown frame's. Reading both resources back does that, as long as the shown one still has the number it was published with. If they match, put the pair on the list and drop the flush.
4. In every other case copy and publish, and start the list again with this pair.

An idle display then costs one frame published for nothing and one comparison for each of its other buffers. After that a flush costs one count. A display that draws is never compared. The ring can use the same list to skip its read back.

A comparison on the GPU, inside the renderer, would save the read backs. The series has none.

### What a guest still has to show

Neither the renderer's tests nor the engine's start a guest. `surface_copy_test` fills color buffers through `transfer_write_iov`. `draw_count_test` draws as a guest's driver does, but it is not Android.

- That a frame Android drew is complete when the engine starts the copy. The engine starts it on the flush that triggers a read back on the ring.
- That the numbers of an idle display stand still. The test shows that a submission which does not name a buffer leaves its number alone. It can't show that SurfaceFlinger sends none that does.
- That nothing SurfaceFlinger writes to a display's buffer goes uncounted. Until a guest has shown it, the engine can check every flush it drops against a read back and report a difference.

## Outputs and app settings

Build the app with `Tools/build-macos.sh`. Open **Android Runtime**, keep the connection on **Local engine**, then choose these.

| App setting | Choose |
| --- | --- |
| Engine | `build/Engine/avo-vmm` for signed images, or `build/Engine/avo-vmm-dev` for development images |
| Android public key | For `avo-vmm`, the `.avbpubkey` file that [release.py](../../Android/Image/release/README.md#the-key-file) wrote beside the image folder. Leave it empty for `avo-vmm-dev` |
| Android images | Your own image folder |
| GPU renderer | The `build/Renderer` folder, or nothing for software rendering |

The renderer folder holds `lib64/`, `licenses/` and `source.properties`. The renderer script replaces an existing `build/Renderer` only if it recognises it as its own.

## Bring your own image

The scripts don't supply Android. Follow [the image guide](../../Android/Image/README.md) to build an ARM64 Cuttlefish `user` image with `EmulatteGuestService`. That image has not been built or booted yet. Without an AOSP build you can [repack a Google CI build](../../Android/Image/remix/README.md) for the developer engine, or [sign one with your own keys](../../Android/Image/release/README.md) for `avo-vmm`.

An image set has these nine files.

```text
boot.img          init_boot.img            vendor_boot.img
super.img         userdata.img             vbmeta.img
vbmeta_system.img vbmeta_system_dlkm.img   vbmeta_vendor_dlkm.img
```

Run [the image verifier](../../Android/Image/verify-images.md) before choosing the folder. It expects all nine. At the first start the app checks that the eight system images are regular files with content. It always passes `--data-size-gib`, so the engine makes a blank data disk and leaves `userdata.img` unused. The app can't authenticate a folder you choose. `avo-vmm` [checks the images](#verified-boot) against the public key, and `avo-vmm-dev` checks nothing. Google apps and Google service packages are not supplied.

## Changes to engine behaviour

Both engines have these changes.

- With `--connections-stdin` the app passes each connection to the engine with a role. `avo-vmm` works only that way. See [Connections from the app](#connections-from-the-app).
- When the parent process exits, the app closes the channel for connections or the engine gets `SIGTERM`, it asks `EmulatteGuestService` to shut Android down over vsock port 5701. It makes that connection inside its own process. The engine allows 30 seconds after parent exit or a closed channel, or 10 seconds after `SIGTERM`, and exits with status 1 if Android stays up. It tries to reach the service every 500 ms and sends one request, even if several of these happen. From then on it refuses `pause`. A normal Stop waits for the guest unless the user confirms a forced stop. A `SIGTERM` or a closed channel before any virtual CPU has run ends the engine at once. After that every stop asks, also while Android still boots. Until the first unlock nobody answers, so such a stop takes the whole 10 seconds and ends with status 1.
- Keys, touches, the gamepad and motion last only as long as the connection that set them. See [Input that lasts](#input-that-lasts).
- `--data-size-gib` creates a sparse data disk. The engine checks the writable disks as one set and rejects malformed sparse images.
- A display change that arrives while the guest acknowledges an earlier one is signalled again.
- Android can't reach the Mac's `127.0.0.1`, the Mac's network addresses or other devices on its local networks. See [Access to the Mac's own servers](#access-to-the-macs-own-servers).
- A guest flush syncs only the partitions written since the last one. Before, it synced all seven writable partitions. Each sync is still an `F_FULLFSYNC` that finishes before the guest gets its answer.
- Android can tell the engine which parts of its data disk are free. The engine counts that, and gives the space back to the Mac only with `--return-free-space`. See [Free disk space](#free-disk-space).
- The engine skips the frames of a display that nobody watches. When a subscriber comes, it publishes the current picture at once.
- It publishes a ring frame only if its pixels changed. Android presents every display when any of them draws, so an idle window would otherwise get as many frames as the busiest one. The engine still reads each of them back to compare.
- With a GPU renderer, a window can get its frames in IOSurfaces instead of the shared memory ring. See [Frames in IOSurfaces](#frames-in-iosurfaces).
- Turning the microphone on opens it for a recording that is already running. Turning it off closes it, and throws away what it recorded and Android has not got yet. A recording that goes on gets silence. After the next `microphone on` it gets only what the microphone records from then on.
- `AVO_VMM_SOUND_TIMING=1` in the engine's environment logs how long each playback took to start. See [Sound timing](#sound-timing).
- With `--cameras`, each camera tells Android which way it looks. Android's camera provider crashes on a camera that doesn't. A camera left out of `--cameras` answers too, because the provider asks it before it skips it.
- An instance stays in the boot state it was made in. Android ties the keys of its data to that state, so the engine refuses to start the disks in another one. See [Exit codes](#exit-codes). So neither engine can start an instance that the other one made.
- `--instance` and `--runtime` must be real folders that belong to you with mode 0700. The engine creates missing ones that way and refuses others. New files get mode 0600 whatever the umask is, and new folders and sockets 0700. With `--shared-dir` the umask applies to all but the disks, because Android's files in that folder follow it too.
- The first log line and `--version` name the variant.

The `harden` patches make these changes. The developer engine doesn't have them.

| | `avo-vmm` | `avo-vmm-dev` |
| --- | --- | --- |
| `--version` | `avo-vmm 0.1.0 release` | `avo-vmm 0.1.0 developer` |
| First log line | `[vmm] avo-vmm 0.1.0 release` | `[vmm] avo-vmm 0.1.0 developer` |
| Images | Only signed ones. See [Verified boot](#verified-boot) | Any |
| Updates in place | Yes. See [Update an instance](#update-an-instance) | Refused |
| Boot state Android sees | Green and locked | Orange and unlocked |
| `super` and `vbmeta` in the guest | Read-only | Writable |
| `--init-boot` | Refused | Boots that file |
| SELinux in the boot configuration | Enforcing | Permissive |
| Sockets in the runtime folder | None. It needs `--connections-stdin` | `control.sock` and `vsock.sock`, also with `--connections-stdin` |
| `--bluetooth` | Refused, because the controller listens on TCP ports of this Mac | Starts the controller |
| Serial console | Off, and there is no `console.sock` | On, through `console.sock` and `console.log` |
| Shutdown after parent exit or `SIGTERM` | Guest service | Guest service and `su 0 reboot -p` on the console |
| `--properties` | Rejected | Added to the ramdisk as `adb_debug.prop` with `force_debuggable` |
| EGL and shader cache settings with a GPU renderer | From the image | Added to the ramdisk the same way |

Both engines write the kernel log to `kernel.log`. They open `logcat.log` for console 2. Development images send Android logs there. Release images remove `seriallogging`, so the file can stay empty. The image builder's `--lab-only-keep-log-stream` keeps the stream for lab tests.

The vsock shutdown request depends on the guest service running, which starts after the first user unlocks. During startup the Mac retries the first app list request, allowing ten seconds per attempt. There is no overall boot deadline.

### Verified boot

`avo-vmm` starts an image only if everything leads back to one public key. It does a bootloader's half of Android Verified Boot, in `avb.rs`. Pass the key with `--avb-key FILE`, in the format that `avbtool extract_public_key` writes. There is no built-in key and no way to turn the check off. Without the flag the engine refuses to start.

Every signature must be RSA with 2048, 4096 or 8192 bits and SHA-256 or SHA-512. Version 1.4 of the format is fine, but not its ML-DSA signatures. The engine refuses a chained image that is missing, and `boot`, `init_boot` or `vendor_boot` if no signature covers it.

This is what gets checked, and what covers a change after that. All of these files are in a folder that your own programs can write while Android runs.

| Image | Checked | If the file changes later |
| --- | --- | --- |
| `vbmeta` | At every start, against the key. Its flags must be zero | Android compares all five with the digest from the engine while it boots, and stops |
| `vbmeta_system`, `vbmeta_system_dlkm`, `vbmeta_vendor_dlkm`, and the ones inside `boot` and `init_boot` | At every start, against the key that `vbmeta` names for each | The same |
| `boot`, `init_boot`, `vendor_boot` | At every start, against their signed hashes | No effect. The engine runs the bytes it checked, from memory |
| The partition table in `super` | At every start. It is unsigned, so both copies must be the same and name `system_b` at most once | No effect. Android gets the checked bytes from memory |
| `system_other`, which is slot B's system in `super` | At every start, against the key and its signed hash tree | No effect, likewise |
| All other partitions in `super` | One block of each, when an instance is made or updated | Android's dm-verity checks each block as it reads it |
| `userdata`, `metadata`, `misc`, `frp` | Never. Android writes them | Nothing covers it. Android can lose its data this way |

Android copies compiled app code out of `system_other` on its first boot. The stock image leaves it unsigned and mounts it without dm-verity, so `avo-vmm` refuses stock, also with the published test key. [release.py](../../Android/Image/release/README.md) signs it. An image without a `system_other` can start. The signed part stays in memory, which was 4.6 MB for a release.

The one block of each partition is the top of its hash tree. It tells a folder that was mixed from two releases before anything runs. Trees of a kind that the engine can't compute, such as BLAKE2b, are left to Android.

`instance.manifest` keeps the highest rollback index of each image that a confirmed release had. The engine refuses an image with a lower one. `--avb-min-rollback INDEX` sets a floor for all images on top, whatever the manifest says. It covers a first install, a start, `update` and `--revert`. `update` checks only the new images, so an instance whose release fell below the floor can't start but can still update. **An app must never carry a floor above the newest release it can install.**

Android gets `verifiedbootstate=green`, `vbmeta.device_state=locked`, `vbmeta.public_key_digest`, the vbmeta size and digest, and `veritymode=enforcing`. When dm-verity finds a block that it can't repair, Android restarts. The engine then exits with 78 instead of starting it again, because the block would still be damaged. We have not seen that exit with a guest. Under an earlier version of the check, such damage left Android in a restart loop.

Three things hold against a program that runs as the same user on this Mac, because the signed app passes them in or checks them itself. They are the key, the lowest rollback index and the lowest image sequence. Everything in the instance folder protects against accidents and against the guest, and not against such a program. It can change the manifest and compute its sum again.

### Exit codes

These are ours. The last line on standard error starts with `error:`.

| Code | Line | Meaning |
| --- | --- | --- |
| 78 | `error: verified boot: <partition>: <word>: <reason>` | The images did not pass. Only `avo-vmm` does this. Nothing ran, except when dm-verity found the damage. From `update` it is about the new images, and from `--revert` about the old ones |
| 79 | `error: <instance>: <reason>` | The disks were made in another boot state or with another key. They are unchanged |
| 80 | `error: update: <word>: <reason>` | The [update](#update-an-instance) didn't happen, and the instance is as it was |
| 81 | `error: instance: busy: <reason>` | An engine or an update holds the instance |
| 81 | `error: instance: none: <reason>` | `update` or `--revert` without an instance |
| 81 | `error: instance: old-layout: <reason>`, or `new-layout`, or `damaged` | The instance can't start. See [state](#the-state-of-an-instance). Nothing was removed or changed |
| 82 | `error: android: wipe: <reason>` | Android asked to erase its data while an update is pending |

The word is for programs and stays the same. The reason is for people and can change.

| Word for the images | Meaning |
| --- | --- |
| `no-key` | `--avb-key` is missing, or its file is not a public key |
| `missing` | An image is not there, or holds no verified boot data |
| `malformed` | The verified boot data or the table of partitions makes no sense, or needs a newer version |
| `unsigned` | No signature covers the image |
| `key` | Another key signed it |
| `signature` | The signed data changed |
| `flags` | The image turns verification off |
| `hash` | The contents changed, or belong to another release |
| `rollback` | It is older than a release this instance confirmed, or than `--avb-min-rollback` |

If a `confirmed` instance answers with `rollback`, offer the update.

| Word after `update:` | Meaning |
| --- | --- |
| `no-clone` | The volume can't clone files |
| `no-space` | The reason says how many bytes it needs and how many are free, or that the disk ran full |
| `pending` | Another update waits. Confirm it or go back |
| `not-pending` | Nothing to go back from |
| `not-unused` | Only from `--if-unstarted`. The new disks may hold data, or can't be judged. Both copies are as they were. Ask the person |
| `older` | A lower Android version or security patch. Android could not open the data |
| `developer` | The developer engine makes no updates |
| `io` | A file operation failed. Check that you own the instance folder and its mode is 0700. |

### Access to the Mac's own servers

By default both engines refuse connections from Android to the Mac and to its local networks. Upstream allows both, so any app with internet permission could reach a local database, a router or a printer. Two flags open them, and neither one includes the other.

| Flag | Lets Android reach |
| --- | --- |
| `--allow-host-loopback` | The Mac's `127.0.0.1`, for TCP and UDP to the same port at `10.0.2.2` |
| `--allow-local-network` | Devices on local networks, private addresses behind a VPN, and the Mac's own network addresses with every service that listens there |

TCP gets a reset. The engine drops UDP and echo requests. The log has a refusal at most once a minute for each protocol and port, with port 0 for echo, and leaves the address out. Discovery messages to multicast and broadcast addresses, such as mDNS, go nowhere and are not logged.

macOS may still ask for [Local Network permission](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) when Android may reach local networks. That decision covers the Mac app and its helpers. The flag is for one instance.

The app passes `--allow-local-network` for an instance once somebody turns on **Allow Android apps to reach your local network** in **Sharing**. The switch appears while the app's own engine runs, and a change takes effect at the next start. The app has no switch for `--allow-host-loopback` and never passes it.

| Destination | Rule |
| --- | --- |
| `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` | Local. Private networks, also routed ones |
| `100.64.0.0/10`, `198.18.0.0/15` | Local. Shared carrier space and benchmarking space, which private tunnels use too |
| `169.254.0.0/16` | Local. Link-local addresses |
| Every address of the Mac, and every subnet on an interface that can broadcast | Local. This covers VPN addresses of the Mac and local networks with public numbers. A public address that is routed through a VPN stays reachable |
| `10.0.2.0/24` | Never forwarded, also if a real network has the same numbers. This is the virtual link, with the exceptions below |
| `0.0.0.0/8`, `127.0.0.0/8` | Never forwarded |
| `224.0.0.0/4`, `240.0.0.0/4` | Never forwarded. Multicast, reserved addresses and broadcast |
| Other IPv4 addresses | Allowed, by the Mac's own routes and firewall |

These are the exceptions on the virtual link.

- `10.0.2.3:53` leads to the Mac's DNS server for TCP and UDP, also if that is on a local network. The engine reads `/etc/resolv.conf` for each UDP query and each new TCP connection. It prefers an IPv4 server and otherwise takes an IPv6 one. It takes UDP answers only from the server that was asked last.
- An address in a DNS answer gets no special access. A connection to it is checked like any other.
- The engine answers ping to `10.0.2.2` and `10.0.2.3` itself, whatever the flags are. It also answers DHCP.

The Mac's addresses can change while Android runs. The engine reads them before it forwards anything, after each network change that macOS reports, and about once a second. It then closes TCP connections that have become local, and it checks each UDP datagram and echo both ways. If it can't read the addresses, it forwards nothing but the exceptions until it can.

The virtual link has no IPv6. The rules cover IPv6 addresses all the same, including IPv4 addresses that are written as IPv6 ones.

### Flags and control commands we added

| Flag | Default | Effect |
| --- | --- | --- |
| `--data-size-gib N` | The image's `userdata.img` | Creates a blank data disk of `N` GiB on first use |
| `--label TEXT` | `-` | The app's name for the images, on first use. 1 to 128 characters of `A-Z a-z 0-9 . _ -`. `state` gives it back |
| `--avb-key FILE` | None. `avo-vmm` needs it | The public key that must have signed the images. See [Verified boot](#verified-boot). `avo-vmm-dev` knows it only for `update` |
| `--avb-min-rollback INDEX` | 0 | The lowest rollback index that may run, for all images |
| `--allow-local-network` | Off | Lets Android reach local devices and the Mac's network addresses. See [Access to the Mac's own servers](#access-to-the-macs-own-servers) |
| `--allow-host-loopback` | Off | Lets Android reach the Mac's `127.0.0.1` at `10.0.2.2` |
| `--connections-stdin` | Off. `avo-vmm` needs it | Takes [connections from the app](#connections-from-the-app) on standard input |
| `--output-gain N` | 1 | Sets linear [speaker gain](#speaker-gain-and-mute) from 0 to 1 before the first sample |
| `--output-muted` | Off | Starts with the speakers muted. Screen recordings still include Android audio |
| `--return-free-memory` | Off | Gives memory that Android has free back to the Mac. See [Free memory](#free-memory) |
| `--return-free-space` | Off | Gives disk space that Android has freed back to the Mac. See [Free disk space](#free-disk-space) |
| `--support-dir DIR` | `~/Library/Application Support/Emulatte` | The folder whose `Displays` holds the windows' lease files. See [Frames in IOSurfaces](#frames-in-iosurfaces) |
| `--version` | | Prints the version and the variant, then exits |
| `--features` | | Prints what the engine supports, then exits. See [Ask what the engine supports](#ask-what-the-engine-supports) |

A control connection takes one command per line and answers `ok` or `error <message>`. It comes [from the app](#connections-from-the-app), or through `control.sock` in the developer engine. These commands are ours.

| Command | Effect |
| --- | --- |
| `subscribe 3 5` | Turns the connection into an event stream with frames from displays 3 and 5 only |
| `subscribe none` | The same without any frames. All other events still arrive |
| `subscribe` | Frames from every display, as before |
| `output-gain <gain>` | Sets linear speaker gain from 0 to 1, including both endpoints |
| `output-mute on` or `output-mute off` | Silences or restores this instance without changing its gain |
| `output-level` | Returns the requested level, for example `ok gain=0.5 mute=on` |
| `stats` | Answers `ok` and one line of counters |
| `update-confirm <number>` | The release in `disks-<number>` works. See [Update an instance](#update-an-instance) |
| `features` | Answers `ok` and what the engine supports, as words on one line |
| `surface-enable`, `surface-accept`, `surface-release`, `surface-refresh`, `surface-fallback` | The window's side of [Frames in IOSurfaces](#frames-in-iosurfaces) |
| `motion <ax> <ay> <az> <gx> <gy> <gz> <mx> <my> <mz>` | Sets the accelerometer in m/s², the gyroscope in rad/s and the magnetometer in µT |
| `motion off` | Returns to a phone standing upright and still, the default |

### Connections from the app

A named socket serves any program of the same user, and macOS can't say for sure who connected to one. So the app makes a socket pair for every connection, passes one end to the engine and keeps the other or gives it to a launcher.

Start the engine with `--connections-stdin` and one end of a `SOCK_STREAM` Unix socket pair as standard input. Check for `passed-connections` in `--features` first. Every other kind of standard input ends the engine with status 1 and `error: --connections-stdin needs a Unix stream socket as standard input`. `avo-vmm` without the flag ends the same way before it creates anything.

#### Records

Send a record of 16 bytes. One that passes a connection carries exactly one descriptor in `SCM_RIGHTS`. Numbers are little-endian. The descriptor is a connected Unix stream socket.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 1 |
| 1 | 1 | Kind | 1 control, 2 guest, 3 lease ended |
| 2 | 1 | Role | 1 manager, 2 window |
| 3 | 1 | Display | See below |
| 4 | 4 | Lease | For the window role the [number of its lease](#when-a-lease-ends), from 1. For the manager 0 |
| 8 | 8 | ID | Yours, not 0. The engine only repeats it and doesn't look for duplicates |

| Kind and role | Display | Where it leads |
| --- | --- | --- |
| Control, manager | 255 | Every command |
| Control, window | 1 to 15 | The [commands for a window](#what-a-window-may-do), for this display only |
| Guest, manager | 255 | Guest port 5701 |
| Guest, window | 1 to 15 | Guest port 5702. The engine first writes this one byte to the guest |
| Lease ended, window | 1 to 15, without a descriptor | [Ends the connections](#when-a-lease-ends) of this window |

The engine answers each record with 16 bytes, in order.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 1 |
| 1 | 1 | Result | See below |
| 2 | 6 | Reserved | 0 |
| 8 | 8 | ID | From the record |

| Result | Meaning |
| --- | --- |
| 0 | Accepted |
| 1 | Unknown version |
| 2 | Kind, role and display don't go together, a window has no lease number, the manager has one, or the ID is 0 |
| 3 | No descriptor, more than one, or one that is not a Unix stream socket. For kind 3, any descriptor |
| 4 | No room for the connection, or the window already has 32 guest connections open. Those that are open are not affected. Try again when some have closed |
| 5 | The lease is over. The connection is closed |

- Keep your copy of the descriptor until the answer arrives, then close it. While your copy is open, the client doesn't see the engine close the connection.
- The first answer comes once the engine has set up Android's devices. A start that copies or checks images takes longer. The engine never waits for a record and starts Android without one.
- After a refused record the channel goes on. The engine closes all descriptors of that record.
- The engine takes one record after another and has no limit per second. Records that it hasn't read yet wait in the socket's buffer, and then your `sendmsg` waits. Read the answers, or both sides wait.
- An answer says nothing about the client. The engine doesn't wait for the client's first byte.
- Close the channel to end everything. The engine first ends every connection that came over it and then shuts Android down. A process that ends does the same. So mark your end close-on-exec, or a child of yours keeps it open.

On a guest connection the client writes `CONNECT <port>` and a line feed within 10 seconds, reads `OK <number>` or an answer that starts with `ERROR`, and then sends its request. The port has to be a number and has no effect. The role decides. Wait for the answer before you send the request, because bytes that arrive together with the first line can get lost. The guest service answers one request on each connection, so expect to pass many.

A window has no guest connection before it holds its lease. The app does what is needed until then on its own connection. On port 5702 the guest allows five seconds for the byte and the first request together. The engine writes the byte as soon as the guest accepts, so ask for a connection only when you have a request to send. The guest decides which operations a window may use. The engine doesn't read them.

The display is the number of the panel in the engine, not Android's display ID. The engine takes the byte only from the record and never falls back from port 5702 to 5701. If the guest refuses the connection, the client gets `ERROR connection refused` and needs a new one. An older image without `window-port` in `image.features` doesn't listen on 5702.

Only passed connections keep a window to its display. A program that can open the developer engine's `vsock.sock` can ask for port 5701, or for 5702 with a byte of its choice.

#### When a lease ends

The engine can't see leases, so the app numbers them. Give each new lease of a display a higher number than the one before, and put it in every record of that window. One counter for all displays works too. When a window loses its lease, or its launcher exits or closes its link to you, send kind 3 with the window role, its display and its lease. Wait for the answer before you lease the display again.

The engine ends every connection that was passed for this display with this lease or an earlier one, control and guest. Once it has answered, no command of that window runs, and nothing more of it goes to Android, even if the client sent it earlier. Android can still finish a request that it had already received.

From then on the engine refuses a record with that lease or an earlier one with result 5. So a request of the old window that you were still working on can't reach the next window's app. A connection that came before the end can't reach the guest either, even if its client had not used it yet.

If you forget the record, the next lease does the same: the first connection with a higher number ends those of the leases before it. The engine also ends a window's guest connections when the last control connection for its display closes. A single one that closes is not enough, because an event stream can drop and reconnect. The engine notices a closed event stream only when it next has an event for it.

#### What a window may do

| Command | On a window's connection |
| --- | --- |
| `features`, `stats` | Yes |
| `key`, `gamepad`, `motion` | Yes. Android has one of each for all displays |
| `display`, `touch` | Its own display |
| `subscribe <display>` | Its own display, and no other one beside it |
| `subscribe none` | Yes |
| `subscribe` | No, because it covers every display |
| `surface-enable`, `surface-accept`, `surface-release`, `surface-refresh`, `surface-fallback` | Its own display |
| Every other command, and any that is added later | No |

A refused command gets `error not allowed` and the connection goes on. A line longer than 64 KiB gets `error the line is too long` and closes the connection. Check only the `error ` prefix. The rest can change.

An event stream of a window carries only `paused`, `resumed` and what is about its own display: `frames`, `frame`, `frames-off`, `surfaces` and `surface`. With `subscribe none` that leaves `paused` and `resumed`, because the engine sends surface lines only on a stream for that display. Every other event stays out, also one that is added later.

For tests, [engine_starter.py](../../Tests/Acceptance/engine_starter.py) starts such an engine and opens named sockets for it. See the [acceptance guide](../../Tests/Acceptance/README.md#use-an-engine-without-named-sockets).

#### Input that lasts

When a control connection closes, the engine lets go of what that connection was the last to set. It lifts its keys and touches, centres the gamepad and puts the phone at rest. So a launcher that is killed leaves no key down and no tilt behind. What another connection has set since stays. A connection that turns into an event stream or the camera feed counts as closed.

**A script has to keep its connection open to hold something.** If it opens one for each command, `key 30 1` is a short press, `touch 0 1:100:100` is a tap, and a drag in several commands is several taps. `motion` ends as soon as the connection does. `tap` and `swipe` are whole gestures and work either way.

The engine reads back every display while a plain `subscribe` is open. When the engine advertises `subscribe-displays`, the app names the displays it needs or sends `subscribe none`.

When the engine checks who is watching a display, it drops disconnected streams as it finds them. Each new subscription also clears dead streams for other displays and for `subscribe none`. A client can close its write end and keep receiving events. There is no timer to wake the engine when the last reader leaves an idle display.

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
| `disk.discards`, `disk.discard_bytes` | Requests that name free parts of the data disk, and the bytes they named, also in parts that the engine refused |
| `disk.discard_rejected`, `disk.discard_errors` | Parts outside the data disk, empty or with unknown flags, and requests that got an error |
| `disk.punched_bytes`, `disk.punch_errors` | Bytes the engine took out of the file, and tries that failed. These and the next three stay 0 without `--return-free-space` |
| `disk.punch_unsupported` | 1 once the volume has said that it can't punch holes. Nothing comes back on this volume. An engine without this key doesn't tell you |
| `disk.punch_us`, `disk.punch_max_us` | The total time those requests took in microseconds, and the longest single request. Android's other disk requests wait meanwhile |
| `net.tcp`, `net.udp` | Network flows open now |
| `net.udp_unsent` | UDP datagrams from Android that the Mac did not take, such as one that is too large or for an address without a route. The log gives each reason at most once a minute, and never the address |
| `memory.reports` | Times the guest named free memory, up to 32 blocks each. Stays 0 without `--return-free-memory`, or if the guest has not loaded its balloon driver |
| `memory.returned_mib` | How much went back to the Mac, all times together |

A display's keys appear once it has had a frame, and an `mmio` key once it has counted something. `console` numbers match `/dev/hvc`, so `console2` is logcat. `isr` counts one read per interrupt. `notify` counts how often Android told a device about new work. The others are `common` for setup, `config`, `memory` for unmapped GPU memory, and `mmio.uart`, `mmio.rtc`, `mmio.cpufreq` and `mmio.pci` outside the virtio devices.

### Ask what the engine supports

Turn an app feature on because the engine lists its word, not because of a version number. Once the engine runs, send `features` on a control connection. Before it starts, run `avo-vmm --features`, because an engine exits when it gets a flag it doesn't know. An older engine answers `error unknown command: features`, or prints its usage and exits with status 1. Treat both as an empty list.

| Word | What you can rely on |
| --- | --- |
| `camera-facing` | Cameras from `--cameras` tell Android which way they look. Without it, don't pass `--cameras` to an Android 17 image |
| `changed-frames` | A `frame` event means new pixels. An idle display sends none, so silence is not a stall. This is about the ring. A `surface` event can repeat the picture |
| `data-size` | `--data-size-gib` |
| `guarded-revert` | `started` in `state`, `--if-unstarted` and `not-unused`. Only in `avo-vmm` |
| `guest-shutdown` | `SIGTERM` and the end of the parent process ask Android's guest service to shut down |
| `instance-state` | `avo-vmm state`, `--label` and exit 81. See [Instance storage](#instance-storage) |
| `live-microphone` | `microphone on` reaches a recording that is already running |
| `local-network-guard` | Android can't reach local networks or the Mac's network addresses unless you pass `--allow-local-network` |
| `loopback-guard` | Android can't reach the Mac's `127.0.0.1` unless you pass `--allow-host-loopback` |
| `milestones` | The `milestone` events, if the image sends them. See [Milestones](#milestones) |
| `min-rollback` | `--avb-min-rollback`. Only in `avo-vmm` |
| `motion` | The `motion` command |
| `output-gain` | [Speaker gain and mute](#speaker-gain-and-mute) at launch and on the control socket |
| `passed-connections` | `--connections-stdin` and the roles. See [Connections from the app](#connections-from-the-app) |
| `private-folders` | `--instance` and `--runtime` must be yours with mode 0700, or the engine refuses to start |
| `return-free-memory` | `--return-free-memory` |
| `return-free-space` | `--return-free-space` |
| `stats` | The `stats` command |
| `subscribe-displays` | `subscribe` takes display numbers or `none` |
| `surface-subscriptions` | Rules 20 to 22 of the surface protocol. An app can leave a display out of `subscribe` while its window is hidden and keep the pool. See [Frames in IOSurfaces](#frames-in-iosurfaces) |
| `surfaces` | The `surface-` commands. The engine refuses `surface-enable` with software rendering, or with a renderer that has no surface copies |
| `updates-in-place` | `update`, `--revert`, `update-confirm`, exit 80 and 82. Only in `avo-vmm` |
| `verified-boot` | It needs `--avb-key` and starts only images signed with that key. Only in `avo-vmm` |

Only the release engine lists `guarded-revert`, `min-rollback`, `updates-in-place` and `verified-boot`. Both variants list the remaining words. A word stays for as long as the feature works the same way.

### Check the engine contract

[contract.json](contract.json) records the words each variant advertises, the lines on a control connection, the records that pass one, the arguments the app passes, exit codes and the fields of a `state` reply. The tests read it directly. There is no code generation.

Version 2 lists the patch series in `engineStages`. Each series includes the earlier ones. An entry's `status` gives the first series that implements it.

| Stage | Engine patches |
| --- | --- |
| `main` | Baseline engine at `7e6d9d4` |
| `instances` | Instance state and boot milestones at `c09b0c9` |
| `updates` | Verified boot, rollback protection and in-place updates at `c3f421d` |
| `extended` | Local network guard and disk discard at `6a543ab` |
| `guarded` | Automatic rollback under the instance lock at `6d3e0ba` |
| `measured` | Punch times and volumes that can't punch holes at `e31ae01` |
| `audio` | Per-instance speaker gain and mute |
| `admission` | Connections from the app |

`measuredDiskCounters` lists the counters that came with `measured`. No feature word came with them, and earlier engines advertise `stats` and `return-free-space` without them. A client has to look for each key and accept that it is missing.

The default check uses `activeEngine`, now `admission`. Change it in the same commit that promotes a patch series. An unexpected feature or missing module fails the check. To check an older series, use its own checkout script and patches and name the stage explicitly, for example `python3 -B Tests/Acceptance/check_engine.py "$engine_dir" --engine updates`.

`app` groups the words Swift uses by client code. The base client uses `main`, instance updates use `held`, the local network switch uses `network`, disk space return uses `space` and automatic rollback uses `guarded`. `sim` marks the acceptance simulator's subset. `smoke` records what the UI fixture advertises, including the optional surface test.

`releaseRequired` marks the three words packaging requires. Both binaries advertise `local-network-guard`. Only the release binary advertises `verified-boot` and `min-rollback`, along with `updates-in-place` and `guarded-revert`. Both binaries parse the update verb. The developer binary refuses changes with exit 80 and the word `developer`.

The boot `args` give the app's fixed arguments. `options` lists optional groups and `engineOnly` lists other flags the parser accepts. With a rollback floor the app passes `--avb-min-rollback` on boot, update and revert. The minimum image sequence applies to downloads and new instances. It never goes to the engine. `updateWords` and `updateValues` extend exit 81 and the state reply from the updates series onward.

Both variants keep local network access and disk space reclamation off by default. The network switch passes `--allow-local-network` only with user consent and `local-network-guard`. Host loopback has a separate flag. The engine reports the discard counters in `diskCounters` even without `--return-free-space`. The app passes the flag only if the engine lists `return-free-space` and the instance has `returnFreeSpace` turned on. The setting defaults to off and has no switch in the app.

Each string in `args` is one form after the command, event or verb. An empty string means no arguments. Angle brackets name fields with examples in `samples`. A vertical bar separates alternatives. The suffixes `?`, `*` and `+` mean optional, zero or more and one or more. For example, `display` takes `<display> <width> <height> <hz>?` or `<display> off`. An exit can lack a stable word. Exit 78 adds a partition before the word.

To add a feature, put the word in `features.rs`, export the patches and update the table above. Add it under `features` with its status and the binaries that print it. Mark each consumer that uses it. Add any new lines, flags or replies and exercise them in the corresponding client or simulator tests.

Run these checks from the repository root on Linux. Set `engine_dir` to a new directory outside the repository for the patched engine.

```sh
Tools/Engine/engine-source.sh checkout "$engine_dir"
python3 -B Tests/Acceptance/check_engine.py "$engine_dir"
python3 -B -m unittest discover -s Tests/Acceptance
PATH="$(Tools/linux-swift.sh):$PATH" swift test --filter EngineContractTests
```

The first check reads the patched Rust source at the `series` tag and just before the first hardening patch. It compares the release and developer variants against the selected series. The offline tests inspect Swift launch code, run the portable Swift encoders and parsers, and talk to the simulator over a socket. Source checks depend on the spelling of the dispatch and format expressions. They can't establish how a running guest behaves.

### Frames in IOSurfaces

The engine is the producer of the protocol in [SurfaceProtocol.swift](../../Runtime/Engine/SurfaceProtocol.swift). Its code is `virtio/gpu/surfaces.rs`, which cites the numbered rules, and `virtio/gpu/surfaces/ffi.rs`, which holds every foreign call. It uses the renderer's [surface copies](#surface-copies) and accepts versions 1 and 2 of them.

A window sends `surface-enable`. The engine makes three surfaces of the size its display shows and offers them. Only the process at the other end of that control connection can fetch them, and only while it holds the lock on `Displays/<window>.lock` in the support folder. The engine reads that folder's path from `--support-dir` and never from a client. An offer nobody fetches within 4 seconds is withdrawn, and the window has to ask again unless it was hidden in that time. A new ring layout withdraws every open offer, and the engine makes a new one after it. Commands for a withdrawn offer never affect a newer one. This is rule 23 of the protocol.

After `surface-accept`, each flush that used to cause a read back starts a GPU copy instead. The engine neither reads the display back nor writes its ring, and frees the ring's memory. Any other subscriber gets no `frame` events for that display meanwhile. `snapshot` still works.

A window is hidden while its process has no event stream that names its display. Another process's stream doesn't count. The engine then copies nothing for it, publishes nothing and offers nothing. An accepted pool stays, and the engine writes to none of the slots it lent. So an app can drop the display from `subscribe` when a window hides and keep its surfaces mapped.

When the process subscribes to the display again, the engine first repeats an open offer and the `surface` event of every slot still lent, because the last stream may have closed with them unread. Then it publishes the current picture in the same pool, changed or not. The window gets a new offer only if its pool ended meanwhile, as when the display changed size.

An event stream that ends gives no slot back, because the window may still read one. The end of the control connection does, also when the process crashed or was killed. From `surface-accept` until the pool ends, the window's process hears of no ring layout for that display. These are rules 17 and 20 to 22 of the protocol.

Each `surface-refresh` costs one more copy of the same picture, but never more than there are free slots, and nothing while the window is hidden. A window that answered every `surface` event with a refresh would keep the two going without end.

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
EMULATTE_RENDERER=/path/to/Emulatte/build/Renderer TMPDIR=/tmp/avo \
    cargo test --locked -p avo-vmm -- --ignored --nocapture surfaces_with_a_renderer
```

### Milestones

The image reports how far it got, as lines in the kernel's log. They hold nothing of the person's. The engine passes each one on as an event, on every event stream including `subscribe none`. A stream that opens later hears those of this boot again. A guest restart starts over.

| Event | Line in the kernel's log | Android has |
| --- | --- | --- |
| `milestone start` | `emulatte-milestone: start` | reached second-stage init, with the vendor's scripts loaded |
| `milestone data` | `emulatte-milestone: data` | reached `post-fs-data`, after it tried to mount the data disk. It doesn't prove that this worked |
| `milestone boot` | `emulatte-milestone: boot` | finished booting. The person's storage can still be locked |
| `milestone unlock` | `emulatte-milestone: unlock` | the person's storage ready. Without a lock that is automatic. The guest service may still be starting |

`unlock` can come before `boot`. On an M3 Pro Android finished booting after 30 seconds on a first boot and after 17 on the next. An image from before the milestones sends none, so without `start` an app can say nothing about how far Android is.

The engine decides nothing by them.

**For the image.** init writes the lines to `/dev/kmsg`, which reaches the engine through the kernel's console, `hvc0`.

```text
on early-init
    write /dev/kmsg "<6>emulatte-milestone: start"\n
on post-fs-data
    write /dev/kmsg "<6>emulatte-milestone: data"\n
on property:sys.boot_completed=1
    write /dev/kmsg "<6>emulatte-milestone: boot"\n
on property:sys.user.0.ce_available=true
    write /dev/kmsg "<6>emulatte-milestone: unlock"\n
```

The `\n` has to come after the closing quote, because init knows no escapes inside quotes. Without it the kernel keeps the line back until something else is logged.

The engine takes a line only if this is all of its text after the kernel's time and thread. So a message that quotes one doesn't count. It passes over a word it doesn't know and a line that comes twice.

### Speaker gain and mute

Check for `output-gain` in `--features` before passing `--output-gain 0.5` or `--output-muted` to `cuttlefish`. The default is full volume, unmuted. Both flags take effect on the first sample. Gain multiplies the amplitude of each channel. A gain of 1 leaves samples unchanged, 0.5 is about −6 dB and 0 is silent. The engine refuses nonfinite values and numbers outside 0 through 1.

The engine stores negative zero and gains below 1/65,536 as zero. Even the largest 16-bit sample rounds to silence below that threshold. At exactly 1/65,536, −32,768 rounds to −1. The gain in an `output-level` reply takes at most 23 characters, including the decimal point.

Use `output-gain 0.5` and `output-mute on` on the control socket. Changing gain while muted stays silent. `output-mute off` restores the latest gain. Query `output-level` to read both settings, including during a fade. They survive a disconnect, device reset or guest reboot in the same engine process. A new process needs the flags again.

For these commands, clients check only the `error ` prefix, including the space. The text after it can change. The contract lists the current replies in `errorExamples`.

| Request | Current reply |
| --- | --- |
| `output-gain 2` or `output-gain loud` | `error output gain must be between 0 and 1` |
| `output-gain` with a missing or extra argument | `error output-gain 0..1` |
| `output-mute yes` | `error output-mute on\|off` |
| `output-level extra` | `error unknown command: output-level extra` |

Live changes fade over 5 ms, starting with the next period sent to the output worker. At 48 kHz stereo with 1,024 frames per period, up to six queued periods (128 ms) can still play before mute begins. Larger periods can take longer. The output device can add further delay.

Android's mixer and clock keep running. Screen recordings keep Android's original audio even while the speakers are muted. The engine retains the original samples of attenuated buffers until their playback callbacks, reusing storage per buffer. This takes up to one extra copy of the output pool. The microphone is independent.

### Sound timing

Set `AVO_VMM_SOUND_TIMING=1` in the engine's environment to find out where the time goes when Android starts to play. It is off by default and changes nothing about the sound. The engine logs a startup line after the first data callback and the transfer of the opening audio to Core Audio. If playback ends sooner, the line shows how far it got.

```text
[vmm] sound: playback startup period-ms 21 ms-from-start prepare -12 tx -3 first-period 121 worker -11 ...
```

The numbers are whole milliseconds from Android's start command, and `-` means that it didn't happen. `prepare` and `tx` can come before it. `callback` is the first buffer that Core Audio gave back, and `data-callback` the first one with sound from Android. A buffer comes back when it is free again, which is not exactly when somebody hears it. `drops` counts the periods lost until then, by reason. The line holds no sound and no names.

PREPARE starts a worker that owns the output queue. Only the worker calls Core Audio for playback. START starts the guest clock. If START never comes, the watchdog retires the unused output after one second, checking every 100 ms. A later START opens another output. An open already inside Core Audio may take longer to return. Its worker closes the stale queue when it returns.

If the output is still opening, the engine saves up to 600 ms of whole periods in memory and keeps returning messages to Android. At 48 kHz stereo with 1,024 frames per period, 28 periods fit (112 KiB). When full, it drops the newest arrival. STOP and RELEASE discard the saved audio and close the output, even without START.

`backlog-periods` counts periods saved while opening. `drained` gives the time in milliseconds from START when the last of those periods entered Core Audio. A dash means there was nothing to drain or the transfer did not complete successfully. Later periods can still be waiting behind them. `waiting-bytes` gives the number of bytes still waiting outside Core Audio at the last pump. The engine samples `latency_bytes` when it completes the guest descriptor, including a held one. It counts waiting audio and guest PCM in buffers reserved for the output worker or still with Core Audio. It excludes lead-in silence and hardware delay.

For a delayed start, look for a second line, `playback caught up`. It gives milliseconds from installation, periods skipped, bytes waiting and device queue depth before the next live period. A gap lets the backlog drain without losing sound and restarts the grace period. After 1.2 seconds of consecutive live ticks, the engine lets the submitted buffers drain to the usual lead-in depth while saving arrivals. Once the newest period fits, it discards only older waiting audio and submits that period. Installation does not count as a tick. Only one cut is allowed per guest stream, even across an output replacement. A second delay on the same stream has to drain naturally. At 48 kHz with 1,024-frame periods that depth is two periods. The cut can sound like a jump in music or speech. This count is separate from startup drops.

For the listening test, use a short clip with a distinct first click and a separate continuous clip with timed flashes and clicks. Check the first click on ten cold starts. For a start with a backlog, check the recording and the recovery line together. With regular callbacks the extra delay should be gone within two seconds of installation. A returned buffer alone cannot confirm this.

For a local development build, quit the app and run `env -u AVO_VMM_MUTE AVO_VMM_SOUND_TIMING=1 build/Emulatte.app/Contents/MacOS/Emulatte`. Select the rebuilt local engine and check the instance's `engine.log`. The release app filters these variables out.

To run the portable backlog tests from the engine checkout on Linux or macOS, use `rustc --edition=2024 --test engine/hvf/vmm/src/virtio/sound/playback.rs -o "$TMPDIR/playback-tests" && "$TMPDIR/playback-tests"` with TMPDIR set to a private scratch directory.

### Free memory

Without `--return-free-memory` the engine keeps every page Android has ever used, also after Android frees it. With it, Linux names its free blocks of 2 MiB and more a few seconds after they become free. The engine gives those to the Mac. Android can use them again at any time and finds zeros in them.

Cuttlefish's stock module list skips `virtio_balloon.ko`. Emulatte [loads it during early init](../../Android/Image/init/init.emulatte.rc). When the image reports `virtio-balloon` and the engine reports `return-free-memory`, the app offers **Return unused memory to this Mac**. Restart Android after changing it. Check `memory.reports` in `stats` to see whether Android has returned any blocks.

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

### Free disk space

`userdata.img` starts as a sparse file and grows as Android writes. Without `--return-free-space` it never shrinks, also after Android deletes something. Android can still tell the engine which parts are free. The engine counts them in `stats` and leaves the file alone. So you can measure what the flag would give back. The app leaves this off by default.

With the flag, the engine punches holes in `userdata.img` where Android says that nothing is left. Android reads zeros from a hole until it writes there again. These are the rules.

- Only the data disk takes part. The engine checks every range of a request first, and changes nothing if one is wrong. Android then gets an error, also without the flag.
- It gives back whole blocks of the Mac's file system, which are 4 KiB on APFS, and leaves smaller ends alone.
- If a punch fails, Android gets an error for that request. The engine doesn't try again.
- If the volume can't punch holes at all, the engine finds out at the first try. It logs that once, sets `disk.punch_unsupported` to 1 and stops trying until Android starts again. Android gets no error, because nothing is lost. The errors that mean this are `ENOTSUP`, `EOPNOTSUPP`, `ENOTTY` and `ENODEV`.
- Failed punches have a log limit of their own, one line a minute. Other disk errors have the same limit apart from it, so neither hides the other. The line gives the offset in `userdata.img` and the length.
- Android's disk requests stay in order. While a write waits for room on a full Mac disk, a discard after it waits too, even if it would make room.
- Space comes back only when nothing else shares it. While an [update](#update-an-instance) is pending, the disks from before it still use theirs and stay as they are. APFS snapshots and other clones of the file do the same.

This is not a way to erase data safely.

Android has run with the flag once, on one Mac. The engine punched about 522 MiB, `userdata.img` went from 701 to 184 MiB, and the files that were checked were intact. Nobody has cut the power, run it for long or checked the file system afterwards. The flag stays off by default until that is done.

The engine's tests punch real holes on APFS. They compare random requests with a model, also on a clone. They kill the process at random moments and check that every request that had its answer is there, flushed or not. That shows what a crash of the engine leaves behind. macOS keeps it in memory, so it doesn't show that a flush reaches the drive or what a power cut leaves. The tests need `TMPDIR` on APFS and fail elsewhere. One mounts a small exFAT disk image and gives each `hdiutil` call at most 60 seconds.

### Instance storage

Before the first start, choose **New data disk** in GiB. The app suggests 64 GiB and passes the choice as `--data-size-gib N`. The new file is sparse. Android formats it on first boot. A direct engine invocation without this option uses the original `userdata.img` template instead.

Emulatte keeps one folder for each instance, named by a UUID that stays the same through every update. Beside the engine's files it keeps `Instance.json`, its own record of the instance's name, its release and its settings. It keeps no copy of the images. It passes the image folder to the engine, which reads it at the first start only, so the folder can move or go afterwards. Choosing a different image folder asks you to set up a new instance. Choosing the same folder keeps the current instance. To test a rebuilt image at the same path, choose **Set Up Another Android…** first. The app never reads the engine's files. It asks `avo-vmm state`. [Instances and updates in the app](../../Docs/Instances.md) has the details.

At first start the engine copies the eight system images into the instance. It creates a blank data disk for a requested size or uses the ninth image, `userdata.img`, as a template. Later starts use the instance folder.

```text
instance.manifest   which folder starts, and whether an update waits
disks-1/            one release: its eight images and the four data disks
  boot.img init_boot.img vendor_boot.img super.img
  vbmeta.img vbmeta_system.img vbmeta_system_dlkm.img vbmeta_vendor_dlkm.img
  userdata.img metadata.img misc.img frp.img
  started           an empty file, there once Android has run from this folder
disks-2/            the next release, while an update waits
```

The engine never writes the eight images again. With `avo-vmm-dev` the guest can write `super.img` and `vbmeta.img`. It refuses separate `--userdata` or `--disks` paths. One engine at a time can use an instance. It locks `vm.lock` there, and the lock ends with the engine, also when it is killed. Stop the VM before backing up the instance, and restore the whole folder together.

**The engine removes a `disks-` folder only if the manifest says that it may.** The manifest names a folder as being made before the folder exists, and as going away before it goes. If a `disks-` folder is there that the manifest doesn't account for, or there is no manifest, the instance is damaged and nothing is removed. The same holds for a folder that an older manifest calls unfinished but that Android has run from. So a manifest that got lost, or that a backup put back alone, costs no data.

You can cancel the first start at any point. Until its last step, one rename, there is no instance. The next start clears what is left and begins again.

There is no migration for an instance of an earlier engine, which kept its disks beside the logs. The engine leaves it alone and refuses it.

#### The state of an instance

```sh
build/Engine/avo-vmm state --instance DIR
```

This prints one line and exits with 0. It starts nothing, changes nothing and takes no lock, so it also works while the engine runs. It exits with 1 if the folder is not yours with mode 0700. Apps ask this and don't read the files.

```text
state=none clone=yes
state=confirmed current=1 label=a91b vbmeta=<64 hex digits> android=17 patch-system=2026-12-05 patch-vendor=2026-12-05 patch-boot=2026-12-05 rollback=1796428801 boot=green key=<64 hex digits> data-size=68719476736 clone=yes
state=pending attempts=1 started=yes current=2 label=5f2c vbmeta=<64 hex digits> android=17 patch-system=2027-01-05 patch-vendor=2027-01-05 patch-boot=2027-01-05 previous=1 previous-label=a91b previous-vbmeta=<64 hex digits> rollback=1796428801 boot=green key=<64 hex digits> data-size=68719476736 clone=yes
state=damaged reason=no-manifest
```

| State | Meaning | A start |
| --- | --- | --- |
| `none` | No instance. A first start that was cut off counts as this too, as long as its manifest is there | Makes it |
| `confirmed` | An instance | Starts it. The image folder, `--label` and `--data-size-gib` have no effect |
| `pending` | An update waits for `update-confirm` | Starts the new release |
| `old-layout` | From an earlier engine, or what is left of that. The engine goes by `disks.manifest` or a disk image beside the logs | Exit 81 |
| `new-layout` | From a newer engine | Exit 81 |
| `damaged` | The manifest and the folders don't fit together | Exit 81 |

| Key | Meaning |
| --- | --- |
| `current`, `previous` | The numbers of the folders that start now and before the update. `previous`, `previous-label` and `previous-vbmeta` are there only while `pending`. Numbers only go up, and a start or an update that failed uses one too |
| `attempts` | Only while `pending`. Starts of the new release that did not end because somebody asked. A running one counts |
| `started` | Only while `pending`. `no` if Android has certainly never run from the disks of `current`. `yes` if it has, or if there is any doubt. A start that somebody stopped counts here, but not in `attempts` |
| `label` | What `--label` said, or `-` |
| `vbmeta` | The SHA-256 of all vbmeta structs, as Android has it in `ro.boot.vbmeta.digest` |
| `android`, `patch-system`, `patch-vendor`, `patch-boot` | The Android version and security patch levels of `current`, from its signed properties. Not there with `boot=orange`, or if the images don't say all four |
| `rollback` | The highest index that a confirmed release of this instance had. Not there with `boot=orange` |
| `boot`, `key` | `green` and the SHA-256 of the public key, or `orange` without a key. Fixed when the instance is made |
| `data-size` | Bytes of `userdata.img` |
| `clone` | Whether the volume can clone files |
| `reason` | `no-manifest`, `manifest` for one that is unreadable, `disks` for one that is missing or has another size, `unknown-disks` for a folder the manifest doesn't account for |

Ignore keys you don't know.

#### Update an instance

```sh
build/Engine/avo-vmm update IMAGES --instance DIR --avb-key FILE [--label TEXT] [--avb-min-rollback INDEX]
build/Engine/avo-vmm update --revert [--if-unstarted N] --instance DIR --avb-key FILE [--avb-min-rollback INDEX]
```

The developer engine refuses updates because it does not verify image signatures.

The first puts a new release into an instance and keeps its data. The second goes back to the release from before. Both need a stopped engine, and print the new `state` line last. You can end them at any time and look at `state` afterwards. The package's `userdata.img` is never used for an existing instance.

An update makes a new folder with the new images and clones of the data disks. The new Android runs on the clones, and the old folder stays as it was until the update is confirmed. So going forward and going back are one rename of the manifest each. A crash leaves the instance in one state or the other. The volume has to be able to clone files, as APFS can.

While an update is pending, the engine works like this.

- It adds 1 to `attempts` after all its checks, right before Android runs. It takes that back if the start ends because somebody asked. That is `SIGTERM`, the end of the parent process, or Android powering itself off.
- A guest restart always ends the engine with 77, also without `--exit-on-reboot`.
- A request to erase the data ends it with 82 instead of 76. **Never erase the data of a pending instance.** The old data is untouched, so offer to go back instead.
- Android's writes take new space, because the old disks keep theirs.

`update-confirm <current>` on the app's control connection ends the update. Send it once the guest service has answered `image.info` with the fingerprint of the new release. The service starts after the first unlock, so a person at the lock screen has not failed. [Milestones](#milestones) don't confirm anything.

| State | Answer |
| --- | --- |
| `pending`, right number | `ok`. The new state is on the disk. The engine raises the rollback indexes in the same step, then deletes the old folder. There is no way back |
| `confirmed`, right number | `ok`. Nothing changes, so sending it twice is safe |
| Another number | `error the current disks are 3` |
| The manifest can't be written | `error not saved: <reason>`. Still `pending`, and Android goes on. Try again |

`--revert` works at any time while the state is `pending`, with a stopped engine. It checks the old system, makes the old folder current again and **deletes the new disks**. If Android has run from them, everything the person did since the update is lost. So it needs the person's yes. An app should offer it for as long as the update is pending.

Going back by hand in the app turns off accessibility sharing for that instance. An automatic return from unused disks keeps the existing choice.

`--revert --if-unstarted N` is the only command an app may use to go back without asking. Use it only with an engine that lists `guarded-revert`. Pass the `current` number from the pending `state`. Under the instance lock, the engine checks the disk number, every required file, the absence of the `started` marker and a zero attempt count. A clean shutdown resets the count for that start but leaves the marker. Keep the whole instance together when restoring a backup. Deleting the marker can make used disks look unused.

If the disks changed, may have been used or cannot be checked, the engine returns 80 with `not-unused` and keeps both copies. A completed update gives `not-pending`. A busy instance or unsupported layout still gives 81. The key, rollback floor and verification of the previous release apply to both forms of `--revert`.

| After a start that was `pending` | The app |
| --- | --- |
| 78 before Android ran, with a complete line, a known image failure, `started=no` and zero attempts | Runs `--revert --if-unstarted` for those same disks if the engine supports it and the previous version meets the rollback floor. On success, starts the old release and says so. On `not-unused`, asks before going back. If the previous release also fails verification, keeps both copies |
| The same with `started=yes`, without `started`, or with an engine that doesn't list `guarded-revert` | Asks whether to go back. dm-verity damage ends here, because Android was running |
| 79, 81, or 78 with `no-key` | Reports its own mistake. It doesn't go back, and leaves both copies |
| 78 with an incomplete line or a word it doesn't know | Leaves both copies, shows the error and lets the person decide |
| 75 before Android ran | Handles the renderer as always. `attempts` did not go up |
| 82 | Asks at once whether to go back |
| Anything else that nobody asked for | Starts again if `attempts` is 1. From 2 it asks whether to go back or try again |

## Defaults and limits

The app starts with 4 virtual CPUs, 4096 MiB of memory, a 720 × 1280 display and software rendering. A new configuration uses the highest reported refresh rate among the Mac's screens, within the supported range. If no screen reports a rate, it starts at 60 Hz. The saved setting applies to all guest displays. The app passes `--no-microphone` to the engine.

| Setting | Accepted |
| --- | --- |
| Virtual CPUs | 1 to the hypervisor's maximum on this Mac |
| Memory | Up to this Mac's physical memory |
| Memory with a GPU renderer | Also at most 30,720 MiB |
| Display width and height | 64 to 8192 pixels each |
| Refresh rate | 24 to 240 Hz |
| `instance.manifest` | 64 KiB. A real one is under 1 KiB |
| `--label` | 128 characters |
| `--avb-min-rollback` | A whole number up to 2^64 - 1 |
| Each `vbmeta` structure | Up to 64 KiB |
| Boot images | Up to 2 GiB each |
| Partition table in `super` | Up to 1 MiB per metadata copy |
| Top block read to check a partition against its image set | Up to 1 MiB on supported hash trees. The test images use 4 KiB. |
| Android version in the release facts | Up to 32 ASCII digits and dots |
| Signed part of `system_other` | Up to 2 GiB. It stays in memory. |
| Parts in one request for free disk space | 126, like the segments of any other disk request |
| Size of one request for free disk space | 2^32 - 1 sectors of 512 bytes together, just under 2 TiB. This is the largest number the device can state |
| Open connections from the app | The smaller of an eighth of the process's file limit and a quarter of `kern.num_taskthreads`. One uses up to four descriptors and two threads. The engine first raises its file limit as far as the hard limit and `kern.maxfilesperproc` allow, so an app opened from the Finder doesn't leave it at 256. It logs the result as `room for N connections from the app` |
| Open guest connections of one window | 32. The next one gets result 4. The app's own have no such limit |
| A line on a window's control connection | 64 KiB. Longer ones close it |
| The `CONNECT` line on a guest connection | 256 bytes, within 10 seconds |
| Free space for an update | 2 GiB, and the size of the images that can't be cloned. The 2 GiB are an estimate of what the first boot of a new release writes |

Display 0 belongs to Android System. Displays 1 to 15 each support ten touch contacts, with one keyboard and one gamepad across the VM. Android's multi-file EGL cache is 128 MiB. The engine's Mac GPU cache uses up to 2 GiB, a 512 MiB file limit and a 30-day retention period. Console logs rotate at 16 MiB. The hybrid vsock transport accepts up to 256 guest-initiated connections and uses a 256 KiB host receive buffer per connection. Darwin's Unix socket paths leave 103 bytes for the complete path before the terminating NUL.

## Signing

The engine gets an ad hoc signature with one entitlement, `com.apple.security.hypervisor`, from [Engine.entitlements](Engine.entitlements). It has no microphone entitlement, keeps library validation on by not requesting an exception, and has no hardened runtime. The script checks the signature and embedded entitlement before it installs the binary. Renderer libraries are signed ad hoc too.

These signatures are for local use. They are not a release or distribution clearance.

## Repeatability

Two clean `--offline` engine builds produced byte-identical output. So did two clean crates.io engine builds and two clean renderer builds. Each pair used the same toolchain. An `--offline` engine differs from a crates.io engine. Other toolchains and other Macs were not compared. The scripts pin sources but not Rust, Xcode, CMake or Ninja.

To keep local paths out of the binaries, the engine script remaps the Cargo home and temporary directory. It skips this if you set `RUSTC_WRAPPER`. The renderer script remaps its work directory for gfxstream only and sets no remap flags for the loader or MoltenVK.

## Test status

On 25 December 2026 an M3 Pro ran the 43-patch release engine from `12b09b42` with software rendering, four virtual CPUs and 4096 MiB of RAM. Two Android 17 `user` images signed with the same test keys carried guest service revision `ac00caf7`. On all five starts the engine reported `boot=green` and all four [milestones](#milestones). Android listed 11 launchable activities each time and shut down cleanly.

| Start | Android build | Time to first app list | Guest service's test file |
| --- | --- | --- | --- |
| Fresh instance | 17174557.1 | 11.917 s | Created at 38 bytes |
| Pending update | 17174557.2 | 5.154 s | Grew from 38 to 70 bytes |
| Manual rollback | 17174557.1 | 4.278 s | Back to 38 bytes |
| Second update, then confirmation | 17174557.2 | 5.148 s | Grew from 38 to 70 bytes |
| Restart at the higher rollback floor | 17174557.2 | 4.149 s | Still 70 bytes |

The engine refused a guarded revert after Android had used the pending disks. A manual revert restored all four original writable disks with matching hashes. The engine refused confirmation for a stale disk number and accepted the current one. The rollback index rose from 1796428801 to 1796428802. Android reported the marker's name and size. We didn't read back its contents or check another app's data. The [acceptance guide](../../Tests/Acceptance/README.md#check-data-across-a-signed-update) describes how to repeat the check.

The [ad hoc Mac bundle](../Release/README.md) built from `236018a7` supplied the 44-patch engine and gfxstream renderer for two further starts on the M3 Pro. With image `17174557.2` and a fresh 64 GiB sparse data disk, the first app list arrived after 14.4 seconds. On restart it took 5.4 seconds. Both starts reported `boot=green`, matched the bundled public key and ended with an Android shutdown and engine exit 0. The app's `--probe` command agreed with Android on SDK 37, 11 launcher activities and the 720 × 1280 primary display.

On the first run the [acceptance runner](../../Tests/Acceptance/README.md#choose-checks) waited for a picture on an empty display before launching the app again. That wait timed out. On restart, the corrected runner checked removal and reattachment first, then required new app content after launch. Settings drew on display 2, resized to 960 × 720 and reopened at 720 × 1280 on display 3. These checks read the shared frame ring. They do not cover native windows, IOSurface presentation, local network filtering, microphone or discard behaviour.

The engine's own tests pass for both engines, with 335 passed and 5 ignored for `avo-vmm`, and 314 passed and 4 ignored for `avo-vmm-dev`. That leaves out the six [that need the hypervisor](#tests-that-need-the-hypervisor). Four ignored tests need the Mac's audio output, a Bluetooth controller, a [renderer](#frames-in-iosurfaces) and a volume that can't clone files. The last two pass too. The fifth takes a folder with a stock, remixed or release image set in `EMULATTE_STOCK_IMAGES`. It accepts the images with their key and finds their Android version, and refuses another key, a flipped bit in each image and a lower rollback index. It passes for a remix and for a signed release.

Before verified boot, both engines booted stock and remixed Android 17 images on an M3 Pro. The release engine now refuses those images. Device tests covered the features of patches 0001 to 0018. Patches 0027 and 0028 ran on a guest as separate changes. A second start of a remixed instance opened its data without an image folder. Current [Android images](../../Android/Image/README.md#boot-milestones) include the four init actions. Older images can boot without sending milestones.

An ARM64 Linux diagnostic booted the Android 17 r2 4 KiB kernel, version 6.18.32, with a test init program. On an M3 Pro it exchanged requests over virtio-vsock and registered keyboard, touch and controller events. Three KMS displays produced distinct red, green and blue pixels in the host frame rings with gfxstream. The surviving displays retained the expected colours after a resize and unplug. This exercises the display transport. Games still need testing.

The same kernel ran patches 0015 and 0017 with its own `virtio-media` and `virtio_balloon` drivers. The test program made the camera provider's calls and found the right direction on both cameras. For memory, three threads took and freed up to 300 MiB each for a minute while 9.9 GiB went back to the Mac. All pages held what was written, and all new ones were zero. [check.py](../../Tests/KernelGuest/README.md#check-the-engine) repeats both checks. It also starts, reopens, damages and repairs an instance, and checks the milestones.

## Before sharing anything

Keep these builds local. Don't commit them, redistribute them or swap in Avo release binaries.

The [engine notice](../../ThirdParty/AvoEngine/README.md) explains the mixed licences. Avo's root licence covers the two Vulkan layer files under Apache 2.0. Avo's notice and Cargo manifests declare BSD 3-Clause for the engine crates, but the archive lacks the full BSD text and a separate engine copyright line. The packaged BSD text uses the standard SPDX wording and the copyright in Avo's notice. Confirm this attribution and review the dependency and renderer notices before distributing a binary.
