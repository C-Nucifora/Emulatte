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

This applies common and `developer` patches and writes `build/Engine/avo-vmm-dev` and `build/Engine/licenses-dev`. It leaves `avo-vmm` and `licenses` alone. Put `--dev` first when you combine it with an archive path or `--offline`.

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

Run the tests with a short `TMPDIR`, because some of them open Unix sockets. In a fresh checkout, run `git switch --detach release` or `git switch --detach developer` to test that build. The editable `engine` branch includes both sets of patches. Use the build script for binaries.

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
- Keep common changes first, release-only commits starting with `harden` next and developer-only commits starting with `developer` last. Developer patches must also apply to the common base without hardening. Check out a fresh tree after export to refresh the variant tags.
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
| 0008 | Lets guest threads compile graphics and compute pipelines concurrently when `--parallel-pipelines` is on. The default is off. |

[MoltenVK patch 0001](moltenvk-patches/0001-omit-the-dxtn-fallback-on-apple-silicon.patch) excludes a DXTn CPU decoder and two Metal decompression kernels on Apple silicon running macOS 15 or later. MoltenVK already uses native 3D compressed textures on this target. Metal still determines which BC formats the GPU supports. See the [Wine credit](../../Docs/Licences.md) for the source history.

[MoltenVK patch 0002](moltenvk-patches/0002-synchronize-shader-variants-and-pipeline-cache-merges.patch) protects [shader variants and pipeline cache merges](#shaders-at-a-first-start).

### Tests in the build

After signing the libraries, the script checks the MoltenVK symbols and embedded shader source for the excluded decoder. It runs five tests against the new renderer. The tests use this Mac's GPU, open no window and start no guest. If one fails, the script stops and `build/Renderer` stays as it was. The test programs stay out of the app.

[`bc_3d_test`](../../Tests/Renderer/bc_3d_test.cpp) reports BC, ETC2 and EAC format support. It asks Metal and Vulkan about BC compression on the same GPU and fails if they disagree. If Metal supports BC, the test requires at least one 3D BC1, BC2 or BC3 format to copy to the GPU and back. It checks two mip levels and the padding between rows and slices for each supported format. Compare its output on the same Mac before and after changing MoltenVK.

[`parallel_pipeline_test`](../../Tests/Renderer/parallel_pipeline_test.cpp) builds four compute pipelines from one shader module in parallel. It then merges the pipeline cache while workers add four more modules. After destroying the source cache, it builds all eight pipelines again and checks that MoltenVK reports a shader cache hit for each. It checks the GPU result on all 16 dispatches.

The gfxstream patches supply `sequence_number_test`, `surface_copy_test` and `draw_count_test`. `sequence_number_test` also checks patch 0008's rule for commands that make pipelines, with and without `AVO_PARALLEL_PIPELINES`. It uses no GPU and no driver, so it cannot show what MoltenVK does with two pipelines at once.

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
- A display that nobody watches keeps no picture in shared memory. Its memory and name go at the next skipped frame. About once a second the engine also looks for such displays, so they go even if the display has stopped drawing. The render thread looks in GPU mode, and a thread named `gpu-sweep` in software mode. The next subscriber gets a new layout under a new name.
- A readback that waits or runs on the renderer's own thread when the last reader leaves publishes nothing and makes no new memory. Emulatte's renderer reads on the render thread, so this only matters with a renderer that has the thread.
- The first frame after boot is still read back for `gpu first-frame`, even with nobody watching. The once-a-second check leaves it alone while it is read and takes it the next time round.
- It publishes a ring frame only if its pixels changed. Android presents every display when any of them draws, so an idle window would otherwise get as many frames as the busiest one. The engine still reads each of them back to compare.
- With a GPU renderer, a window can get its frames in IOSurfaces instead of the shared memory ring. See [Frames in IOSurfaces](#frames-in-iosurfaces).
- Turning the microphone on opens it for a recording that is already running. Turning it off closes it, and throws away what it recorded and Android has not got yet. A recording that goes on gets silence. After the next `microphone on` it gets only what the microphone records from then on.
- `AVO_VMM_SOUND_TIMING=1` in the engine's environment logs how long each playback took to start. See [Sound timing](#sound-timing).
- With `--cameras`, each camera tells Android which way it looks. Android's camera provider crashes on a camera that doesn't. A camera left out of `--cameras` answers too, because the provider asks it before it skips it.
- An instance stays in the boot state it was made in. Android ties the keys of its data to that state, so the engine refuses to start the disks in another one. See [Exit codes](#exit-codes). So neither engine can start an instance that the other one made.
- `--instance` and `--runtime` must be real folders that belong to you with mode 0700. The engine creates missing ones that way and refuses others. New files get mode 0600 whatever the umask is
- Both engines require `--runtime` outside the instance folder. Only the developer engine binds sockets there.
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

`instance.manifest` keeps the highest rollback index of each image that a confirmed release had. The engine refuses an image with a lower one. `--avb-min-rollback INDEX` sets a floor for all images on top, whatever the manifest says. Without it the floor is 0. It covers a first install, a start, `update` and `--revert`. `update` checks only the new images, so an instance whose release fell below the floor can't start but can still update. **An app must never carry a floor above the newest release it can install.**

Android gets `verifiedbootstate=green`, `vbmeta.device_state=locked`, `vbmeta.public_key_digest`, the vbmeta size and digest, and `veritymode=enforcing`. When dm-verity finds a block that it can't repair, Android restarts. The engine then exits with 78 instead of starting it again, because the block would still be damaged. We have not seen that exit with a guest. Under an earlier version of the check, such damage left Android in a restart loop.

Three things hold against a program that runs as the same user on this Mac, because the signed app passes them in or checks them itself. They are the key, the lowest rollback index and the lowest image sequence. Everything in the instance folder protects against accidents and against the guest, and not against such a program. It can change the manifest and compute its sum again.

### Exit codes

These are ours. The last line on standard error starts with `error:`.

| Code | Line | Meaning |
| --- | --- | --- |
| 1 | `state` could not open the instance folder | Launcher cleanup skips this instance for the current inventory. Check folder ownership, permissions and disk availability. A temporary disk error can also cause this exit. |
| 78 | `error: verified boot: <partition>: <word>: <reason>` | The images did not pass. Only `avo-vmm` does this. Nothing ran, except when dm-verity found the damage. From `update` it is about the new images, and from `--revert` about the old ones |
| 79 | `error: <instance>: <reason>` | The disks were made in another boot state or with another key. They are unchanged |
| 80 | `error: update: <word>: <reason>` | The [update](#update-an-instance) didn't happen, and the instance is as it was |
| 81 | `error: instance: busy: <reason>` | An engine or an update holds the instance |
| 81 | `error: instance: none: <reason>` | `update` or `--revert` without an instance |
| 81 | `error: instance: old-layout: <reason>`, or `new-layout`, or `damaged` | The instance can't start. See [state](#the-state-of-an-instance). Nothing was removed or changed |
| 81 | `error: instance: replaced: <reason>` | The instance's folders are not the ones on its record: it was copied, restored or put together by hand, or a `disks-` folder was swapped. Nothing was removed, emptied or written. [`adopt`](#take-an-instance-as-it-is) takes it as it is, once a person has said so |
| 81 | `error: instance: leftover: <reason>` | A `disks-` folder that the instance gave up is still there, and is another folder than the one on record. The engine did not remove it. Look at what it holds and move it out of the instance |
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
| `--avb-key FILE` | None. `avo-vmm` needs it | The public key that must have signed the images. See [Verified boot](#verified-boot). `avo-vmm-dev` knows it, and `--avb-min-rollback` with it, only for `update` and `adopt`, and ignores both there |
| `--avb-min-rollback INDEX` | 0 | The lowest rollback index that may run, for all images |
| `--allow-local-network` | Off | Lets Android reach local devices and the Mac's network addresses. See [Access to the Mac's own servers](#access-to-the-macs-own-servers) |
| `--allow-host-loopback` | Off | Lets Android reach the Mac's `127.0.0.1` at `10.0.2.2` |
| `--connections-stdin` | Off. `avo-vmm` needs it | Takes [connections from the app](#connections-from-the-app) on standard input |
| `--output-gain N` | 1 | Sets linear [speaker gain](#speaker-gain-and-mute) from 0 to 1 before the first sample |
| `--output-muted` | Off | Starts with the speakers muted |
| `--return-free-memory` | Off | Gives memory that Android has free back to the Mac. See [Free memory](#free-memory) |
| `--return-free-space` | Off | Gives disk space that Android has freed back to the Mac. See [Free disk space](#free-disk-space) |
| `--parallel-pipelines` | Off | Lets pipelines that several guest threads make at once be made at once on the Mac. For measuring. See [Shaders at a first start](#shaders-at-a-first-start) |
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

The engine's results stay below 16. The app answers its launchers in the same byte, and its own reasons start at 16.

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

If you forget the record, the first connection with a higher lease number ends the earlier leases. The engine also ends a window's guest connections when its last control connection closes. An event stream counts as a control connection. The engine notices when its client closes it, even while there are no events to send. A client that only shuts down its writing half still receives events.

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

When the engine checks who is watching a display, it drops disconnected streams as it finds them. Each new subscription also clears dead streams for other displays and for `subscribe none`. A client can close its write end and keep receiving events. The once-a-second check for unwatched displays asks the same question of each display that has a picture in shared memory, so the last reader of an idle display is missed within about a second.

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
| `disk.discard_outside` | Parts on a partition other than the data disk. The engine ignores them by design |
| `disk.discard_rejected`, `disk.discard_errors` | Parts that are empty, have unknown flags or don't lie on one partition, and requests that got an error. For space that didn't come back, look at `disk.punch_errors` |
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
| `instance-adopt` | `avo-vmm adopt`, and an engine that takes no instance as it finds it: a copy or a restore is `replaced` until then |
| `instance-held` | `held=yes` in `state`, the lock on the instance folder, and an engine that reaches the instance through the folder it has open, wherever that folder is moved. `update-confirm` waits for Android with it |
| `instance-identity` | A serial number and network addresses of each instance's own, from the `identity` file in its folder, and `adopt --copy`. See [What Android can tell one instance by](#what-android-can-tell-one-instance-by) |
| `instance-state` | `avo-vmm state`, `--label` and exit 81. See [Instance storage](#instance-storage) |
| `live-microphone` | `microphone on` reaches a recording that is already running |
| `local-network-guard` | Android can't reach local networks or the Mac's network addresses unless you pass `--allow-local-network` |
| `loopback-guard` | Android can't reach the Mac's `127.0.0.1` unless you pass `--allow-host-loopback` |
| `milestones` | The `milestone` events, if the image sends them. See [Milestones](#milestones) |
| `min-rollback` | `--avb-min-rollback`. Only in `avo-vmm` |
| `motion` | The `motion` command |
| `output-gain` | [Speaker gain and mute](#speaker-gain-and-mute) at launch and on the control socket |
| `parallel-pipelines` | `--parallel-pipelines`. See [Shaders at a first start](#shaders-at-a-first-start) |
| `passed-connections` | `--connections-stdin` and the roles. See [Connections from the app](#connections-from-the-app) |
| `private-folders` | `--instance` and `--runtime` must be yours with mode 0700, or the engine refuses to start |
| `private-sound` | Nothing Android plays is copied into shared memory, and no `audio playback` event is sent |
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
| `outside` | Discards on other partitions ignored and counted |
| `locked` | The folder lock and the open folder, folders on record in layout 2, `held` in `state`, a confirm that waits for `milestone data`, nothing removed before a sync, `--runtime` outside the instance, a stricter manifest, and no sound in shared memory |
| `admission` | Connections from the app |

`measuredDiskCounters` lists the counters that came with `measured`, and `outsideDiskCounters` the one that came with `outside`. No feature word came with them, and earlier engines advertise `stats` and `return-free-space` without them. A client has to look for each key and accept that it is missing.

The default check uses `activeEngine`, now `admission`. Change it in the same commit that promotes a patch series. An unexpected feature or missing module fails the check. To check an older series, use its own checkout script and patches and name the stage explicitly, for example `python3 -B Tests/Acceptance/check_engine.py "$engine_dir" --engine updates`.

`app` groups the words Swift uses by client code. The base client uses `main`, instance updates use `held`, the local network switch uses `network`, disk space return uses `space` and automatic rollback uses `guarded`. `sim` marks the acceptance simulator's subset. `smoke` records what the UI fixture advertises, including the optional surface test.

`releaseRequired` marks the features packaging checks. Both binaries advertise `local-network-guard` and `instance-state`. The release binary also needs `verified-boot`, `min-rollback` and `updates-in-place`. Only the release binary advertises `guarded-revert` for automatic rollback. Both binaries parse the update verb. The developer binary refuses changes with exit 80 and the word `developer`.

`lockedErrors` has the answers to `update-confirm` that came with `locked`, `lockedWords` the words of exit 81 and `lockedValues` the reasons in `state`. `required` on a flag names the stage from which a start refuses to go without it. The Swift client checks for `instance-held` before using the new confirmation replies. It reads `held` and the optional `leftover` name from `state`.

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

The first check reads the patched Rust source at the `release` and `developer` tags. It compares the release and developer variants against the selected series. The offline tests inspect Swift launch code, run the portable Swift encoders and parsers, and talk to the simulator over a socket. Source checks depend on the spelling of the dispatch and format expressions. They can't establish how a running guest behaves.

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

### Shaders at a first start

A game's first start can show nothing new for many seconds. The Mac compiles the game's shaders then, and it does so when the game makes a pipeline. This section says where that time goes, what `--parallel-pipelines` changes, and what is cached. It comes from reading the sources at our pins. Only the lab can say how long each part takes: [the recipe](../../Tests/Compatibility/shader-start.md).

**The way of one pipeline.** The guest's Vulkan driver sends `vkCreateGraphicsPipelines` to gfxstream. A decoder thread of gfxstream, one for each guest thread, runs it (`VkDecoder::Impl::decode` in `host/vulkan/vk_decoder.cpp`, then `on_vkCreateGraphicsPipelines` in `vk_decoder_global_state.cpp`, which holds no lock during the driver's call). It passes through the engine's layer (`CreateGraphicsPipelines` in `layer/native_astc.c`) into MoltenVK. There, on that same thread and one stage after another:

1. `MVKShaderModule::getMTLFunction` has SPIRV-Cross translate the shader to Metal's language (`MVKShaderModule::convert`).
2. `MVKShaderLibraryCompiler::newMTLLibrary` asks Metal for a library of that source (`newLibraryWithSource:`) and waits.
3. `MVKRenderPipelineCompiler::newMTLRenderPipelineState` asks Metal for the pipeline (`newRenderPipelineStateWithDescriptor:`) and waits.

Metal does steps 2 and 3 in its compiler service, a process of its own named `MTLCompilerService`.

**Three things keep it to one at a time.**

- **gfxstream.** A guest process numbers its Vulkan commands, and a decoder starts command n only when command n − 1 is done. Godot makes pipelines on several worker threads at once, and they arrive here one after another, each waiting for the compiler. Our patch 0005 already lets the waiting decoders sleep.
- **MoltenVK.** Steps 1 and 2 run under the lock of the `VkPipelineCache` that the pipeline was made with (`MVKPipelineCache::getShaderLibrary`), so pipelines that share a cache take turns there. Step 3 is outside it.
- **Metal.** It runs only so many compilations at a time, unless `MTLDevice.shouldMaximizeConcurrentCompilation` is set. MoltenVK sets it from `MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION`, which is off by default and needs macOS 13.3.

**`--parallel-pipelines`** lifts the first and the third. It is off by default and is there to measure with. The app does not pass it.

- It sets `AVO_PARALLEL_PIPELINES=1` for the renderer. With that, renderer patch 0008 has `vkCreateGraphicsPipelines` and `vkCreateComputePipelines` give their number up before they run, as gfxstream itself does for the commands that only wait (`vkQueueWaitIdle`, `vkWaitForFences`, `vkWaitSemaphores`, `vkDeviceWaitIdle`). The next command of another guest thread starts at once. The renderer says once in the log that it took the switch.
- It sets `MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION=1`, unless the environment already has a value for it.
- Without the flag the engine takes `AVO_PARALLEL_PIPELINES` out of the environment, so only the flag turns this on.

What it does not lift is MoltenVK's lock: steps 1 and 2 of pipelines that share a cache still take turns. A game that makes its pipelines on one thread gains nothing.

**Keep the switch in the lab.** MoltenVK patch 0002 fixes two races in 1.4.0.

- `MVKShaderLibrary::getMTLFunction` locks the map of macro variants only while it finds or adds an entry. Threads that ask for the same variant share one compilation. Different variants can compile together.
- `MVKPipelineCache::mergePipelineCaches` locks each source against concurrent inserts unless the caller handles synchronisation. Vulkan requires the caller to synchronise the destination by default. With internally synchronised merges, MoltenVK takes both locks together to avoid deadlock when two threads merge in opposite directions.

On a Mac, check the results of concurrent specialisations and cache merges on Metal, including reuse after the source cache is destroyed. Run the [game tests](../../Tests/Compatibility/shader-start.md) with the switch off and on before drawing conclusions about speed or stability.

**The log names the stall.** The engine's layer times every graphics pipeline. When pipelines have been made for three seconds with no pause of more than a second, it writes `[gpu 12:01:02] making pipelines for 3.0 s so far (41 made): …`, and again for every five seconds more. Compute pipelines are not counted.

**What is cached, and where.**

| Cache | Holds | Lives | Keyed by | Goes when | Bound |
| --- | --- | --- | --- | --- | --- |
| Metal's shader cache | Compiled shaders, steps 2 and 3 | On the Mac, in `<AVO_GPU_CACHE_DIR>/<key>/metal`. The app sets the folder to `GPU` in its cache folder. One for the Mac account, shared by every instance | The key folder: the renderer's `Pkg.Revision`, the Vulkan driver's name, the processor's name and the macOS build. Inside, Metal keys each entry by the shader | Another key's folder goes after 30 days without use, or oldest first when everything is over 2 GiB. The current one is emptied only if it alone is over 2 GiB | 512 MiB for each of Metal's files, 2 GiB in all |
| MoltenVK's pipeline cache | Translated shader source, step 1 | In the engine's memory. It outlives the engine only as the bytes that the guest asks for (`vkGetPipelineCacheData`) and keeps | MoltenVK's revision, the macOS version and GPU family, and one MoltenVK setting. Other data is ignored | With the guest's copy | The guest's |
| Android's EGL blob cache | For OpenGL ES apps: ANGLE's programs, with MoltenVK's bytes inside | On the data disk, for each app | The app, and Android's build | With the app's data, or when the image changes | 128 MiB |
| A game's own cache | For Vulkan games such as Godot's: its SPIR-V and MoltenVK's bytes | In the game's data on the data disk | The game's own | With the game's data | The game's |

Our renderer's `Pkg.Revision` is the fixed word `emulatte.1`, so a new engine or renderer keeps the Mac's cache. A macOS update starts a new one.

- **An engine restart** keeps all four. A warm start skips steps 1 to 3 where the shaders are the same.
- **An app update** keeps the Mac's cache, and each shader that did not change is found there. What the app does with its own data is the app's.
- **An image update** keeps the Mac's cache and the games' own caches. Android drops its EGL blob caches when its build changes (not checked here).
- **A copy of an instance** has the data disk's caches. On the same Mac it also shares the Mac's cache. On another Mac it starts cold there.
- **Removing an instance** leaves the Mac's cache as it is: the shaders of that instance's apps stay until the folder goes.

The Mac's cache holds compiled shader code of the apps that ran, in any instance, and a `last-used` file with the renderer's path, the processor's name and the macOS build. It holds no account, no file of the person's and no app name. Whoever can read the folder could tell from the shaders which apps ran.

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

Android's mixer and clock keep running. The engine keeps no copy of the original samples, muted or not. The microphone is independent.

What Android plays stays in the audio path. Earlier engines also copied the last ten seconds into shared memory named `/avo.<pid>.audio` and announced it with the `audio playback` event, for a recorder that was never built. Any program of the same user could open it. An engine with `private-sound` makes no such memory and sends no such event. The app no longer listens for it: from an older engine the line is one more unknown event, dropped without a log entry. An older engine that is killed leaves the memory behind, so the app removes the name `/avo.<pid>.audio` whenever an engine it started has ended, whether or not that engine made one.

### Developer output capture

Only `avo-vmm-dev` accepts `AVO_VMM_OUTPUT_WAV`. Set it for one invocation only. The development app inherits its environment. The engine prints the path to stderr when recording starts. A new file saves all speaker PCM after gain and mute, including lead-in silence. It can contain private audio. Use a disposable test guest. See the [speaker lab](../../Tests/Lab/README.md#check-speaker-output) for the format, limits and checks. This is independent of the original audio used for screen recordings.

### Sound timing

Set `AVO_VMM_SOUND_TIMING=1` in the engine's environment to find out where the time goes when Android starts to play. It is off by default and changes nothing about the sound. After the first data callback, the engine logs a startup line once it knows whether Core Audio accepted all the saved audio. If playback ends sooner, the line shows how far it got.

```text
[vmm] sound: playback startup period-ms 21 ms-from-start prepare -12 tx -3 first-period 121 worker -11 ...
```

The numbers are whole milliseconds from Android's start command, and `-` means that it didn't happen. `prepare` and `tx` can come before it. `callback` is the first buffer that Core Audio gave back, and `data-callback` the first one with sound from Android. A buffer comes back when it is free again, which is not exactly when somebody hears it. `drops` counts the periods lost up to the first data callback, by reason. `enqueue-error` also includes rejections of saved periods that arrive after that callback. The line holds no sound and no names.

PREPARE starts a worker that owns the output queue. Only the worker calls Core Audio for playback. START starts the guest clock. If START never comes, the watchdog retires the unused output after one second, checking every 100 ms. A later START opens another output. An open already inside Core Audio may take longer to return. Its worker closes the stale queue when it returns.

If the output is still opening, the engine saves up to 600 ms of whole periods in memory and keeps returning messages to Android. At 48 kHz stereo with 1,024 frames per period, 28 periods fit (112 KiB). When full, it drops the newest arrival. STOP and RELEASE discard the saved audio and close the output, even without START.

If the output stalls, the replacement queue takes back periods the worker has yet to submit. The oldest go first and keep the gain and mute already applied to them. The worker can still return these periods while it waits for the playhead. Once it calls Core Audio to submit a buffer, the engine skips that buffer on restart because Core Audio might already have accepted it.

`backlog-periods` counts periods saved while opening. `drained` gives the time in milliseconds from START when the last of those periods entered Core Audio. A dash means there was nothing to drain or the engine could not confirm every submission. Replacing an output during a submission can leave its result unknown. When the output reopens, live audio between saved periods still counts as live. A late reply from the old output cannot hide a later failure on the new one. Other periods can still be waiting. `waiting-bytes` gives the number of bytes still waiting outside Core Audio at the last pump. The engine samples `latency_bytes` when it completes the guest descriptor, including a held one. It counts waiting audio and guest PCM in buffers reserved for the output worker or still with Core Audio. It excludes lead-in silence and hardware delay.

For a delayed start, look for a second line, `playback caught up`. It gives milliseconds from installation, periods skipped, bytes waiting and device queue depth before the next live period. A gap lets the backlog drain without losing sound and restarts the grace period. After 1.2 seconds of consecutive live ticks, the engine lets the submitted buffers drain to the usual lead-in depth while saving arrivals. Once the newest period fits, it discards only older waiting audio and submits that period. Installation does not count as a tick. Only one cut is allowed per guest stream, even across an output replacement. A second delay on the same stream has to drain naturally. At 48 kHz with 1,024-frame periods that depth is two periods. The cut can sound like a jump in music or speech. This count is separate from startup drops.

While waiting to make that cut, a full backlog can hold its oldest period in a free output buffer. A gap sends it first. If playback continues, it counts toward the skipped periods. The queue size stays the same.

For the listening test, use a short clip with distinct first and last clicks and a separate continuous clip with timed flashes and clicks. Check both clicks on ten cold starts. For a start with a backlog, check the recording and the recovery line together. With regular callbacks the extra delay should be gone within two seconds of installation. A returned buffer alone cannot confirm this.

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

The last row is the price. Memory that went back has to come from the Mac again, and this Mac was short of memory at the time. Memory that Android holds as file cache is not free, and stays.

On 26 December 2026 a separate [Android 17 lab run](../../Tests/Lab/README.md#memory-results-on-26-december-2026) on an M3 Pro recorded a median idle footprint of 5,262 MiB with the flag off and 5,201 MiB with it on. The two boots shared the Mac's file cache. This single run can't predict the cost of a second guest.

The footprint of the engine, which Activity Monitor shows as its memory, can be larger than what it uses. macOS counts a page twice when both the guest and the engine have touched it, as with data read from the disk. In a test, 512 MiB of guest memory that the process then read counted as 1,026 MiB.

### Free disk space

`userdata.img` starts as a sparse file and grows as Android writes. Without `--return-free-space` it never shrinks, also after Android deletes something. Android can still tell the engine which parts are free. The engine counts them in `stats` and leaves the file alone. So you can measure what the flag would give back. The app leaves this off by default.

With the flag, the engine punches holes in `userdata.img` where Android says that nothing is left. Android reads zeros from a hole until it writes there again. These are the rules.

- Only the data disk takes part. Android also frees sectors on other partitions, such as `metadata`. The engine ignores such a range, answers that all is well and does the other ranges of the request. A discard is only a hint, so nothing is lost. `disk.discard_outside` counts these ranges, and the log says so once for each start of Android.
- The engine checks every range of a request first, and changes nothing if one is wrong. That is a range that is empty, crosses the edge of a partition, or lies in a gap, in the partition table or past the end. Android then gets an error, also without the flag.
- It gives back whole blocks of the Mac's file system, which are 4 KiB on APFS, and leaves smaller ends alone.
- If a punch fails, Android gets an error for that request. The engine doesn't try again.
- If the volume can't punch holes at all, the engine finds out at the first try. It logs that once, sets `disk.punch_unsupported` to 1 and stops trying until Android starts again. Android gets no error, because nothing is lost. The errors that mean this are `ENOTSUP`, `EOPNOTSUPP`, `ENOTTY` and `ENODEV`.
- Failed punches have a log limit of their own, one line a minute. Other disk errors have the same limit apart from it, so neither hides the other. The line gives the offset in `userdata.img` and the length.
- Android's disk requests stay in order. While a write waits for room on a full Mac disk, a discard after it waits too, even if it would make room.
- Space comes back only when nothing else shares it. While an [update](#update-an-instance) is pending, the disks from before it still use theirs and stay as they are. APFS snapshots and other clones of the file do the same.

This is not a way to erase data safely.

In an earlier Android run on one Mac, the engine punched about 522 MiB with the flag on. The allocation for `userdata.img` went from 701 to 184 MiB, and the files that were checked were intact.

The baseline check on 26 December 2026 was invalid. It checked a mounted file system and hit an assertion on a quota file.

The revised check passed twice on an M3 Pro with 36 GB of memory and macOS 27.0.1, in 9.4 and 8.1 seconds. Each test shut Android down cleanly and booted it cold. The unmount checkpoint showed "No error was reported" and the stored files had matching hashes. This confirms clean unmounts and that the checked files survived. It doesn't establish full file system consistency or measure how much disk space the Mac got back. Power loss and long runs remain untested. The flag stays off by default.

The engine's tests punch real holes on APFS. They compare random requests with a model, also on a clone. They kill the process at random moments and check that nothing is on the disk that [a kill can't explain](#what-is-on-the-disk-after-the-engine-is-killed), without a flush too. That shows what a crash of the engine leaves behind. macOS keeps it in memory, so it doesn't show that a flush reaches the drive or what a power cut leaves. The tests need `TMPDIR` on APFS and fail elsewhere. One mounts a small exFAT disk image and gives each `hdiutil` call at most 60 seconds.

### When the Mac's disk is full

**The free space that macOS reports doesn't tell you whether a write will succeed.** On 26 December 2026 a test on one hosted virtual Mac with macOS 27.0.1 filled APFS sparse images until extending a file by 4 KiB failed. The volumes still reported free space.

| | 250 MB volume | 4 GB volume |
| --- | --- | --- |
| Free space reported when full | 5.5 MB | 33.6 MB |
| Creating, closing and removing an empty file | `ENOSPC` | `ENOSPC` |
| Writing an existing 4 KiB block again | Works | Works |
| Longest wait for new space, after the large file was deleted | 44 ms | 14 ms |

The first three rows held in all four rounds. The last row gives the longest wait in the two rounds that kept the writer running. That time includes retry timing and `fsync`. In the other two rounds a new process did the write, which took 110 and 122 ms on the small volume and 78 and 125 ms on the large one. The test didn't record which step of the empty-file check failed. A real disk can differ.

So code can use the number for an estimate or an early warning, and must still handle `ENOSPC` and `EDQUOT` from the write itself. Create files you'll need in advance. Even then, writing more data may fail.

The engine does that for Android's disks. A write or flush that fails with `ENOSPC` or `EDQUOT` waits. The engine tries the waiting requests again, oldest first, after 100, 200, 400, 800 and 1,600 ms, then every 2 seconds. These retries don't look at the free space. Pausing Android can delay them, and a reset of the disk device ends them. If the engine can't start the thread for the retries, the waiting requests fail. A discard isn't tried again.

An [update](#update-an-instance) does look first. It refuses with `no-space` unless the estimated copy and 2 GiB more are free. If the disk runs full while it copies, it gives `no-space` too. A quota that runs out (`EDQUOT`) gives another error.

These places read the free space. None of them takes the number as proof that a write succeeded.

| Place | What it does with the number |
| --- | --- |
| Storage choice at setup (`InstanceStore`, `RuntimeView`) | Shows it |
| Message after a refused update (`UpdateFlow`) | Shows the numbers from the engine's refusal |
| Check of the Linux build host (`Android/Image/preflight.sh`) | Warns below 400 GB, or 150 GB for an existing checkout. It doesn't stop the build |
| Android download (`ImageStore`) | Refuses with `insufficientSpace`, or `freeSpaceUnknown` if the number is unknown |
| APK inspection (`InspectionBudget`) | Unpacks at most half of it. Refuses if the number is unknown |
| Receiving a file from Android (`GuestFiles`) | Takes at most the free space less 2 GiB, or half of it if that is more. If the number is unknown, it takes at most the size that Android gave, and refuses a file without one |
| Shared folders (`FolderAccess`) | Refuses to extend a file with `EFBIG` if both of its readings are too small. Appending isn't checked |
| Engine update (`instance.rs`) | Refuses with `no-space`, as above |
| `--shared-dir` (`virtio/fs/server.rs`) | Passes the Mac's numbers on to Android |

Game data imports (`GuestObb`) use the free space that Android reports for its own disk.

### What is on the disk after the engine is killed

This is what the engine is meant to leave if it ends in the middle of its work, by a crash or a forced stop, while macOS keeps running. Two hosted Mac tests found exceptions. The cause is still unknown.

- **A write that Android got a success for** should be there whole, until a later write or discard to the same place. That doesn't need a flush, because macOS has the data.
- **A write that was under way** can have stopped at any byte, also inside a sector. Each byte in its range is the old one or the new one. A later part can be there while an earlier one isn't. Where the disk was empty before, the old bytes are zeros.
- **A discard that was under way** can be done for its first ranges and not for the rest. The engine gives back one range after the other. In the range where it stopped, each 4 KiB block is as before or zeros.
- **Everything else** should be as before.

**A power cut of the Mac is another matter.** Then only what reached the drive counts. Nobody has tested that, not even for what Android had flushed.

**Two failures remain open for release.**

- On 26 December 2026 a test found 8 KiB in an unfinished write that matched neither the old nor the new data. The bytes matched data Android had freed elsewhere on the same test disk. This happened once in about 38,000 forced stops on hosted Macs.
- On 30 December 2026 [a hosted run](https://github.com/C-Nucifora/Emulatte/actions/runs/52770838472/job/163335004989) found a different mismatch. With seed 101, the child reported 98 requests. The next write was far from sector 856, which contained the name of a mock boot image followed by zeros. An earlier discard ended just before that sector after rounding to whole blocks. The mismatch was still present a second later. The same commit passed on a rerun.

Neither case establishes which operation caused the change. The test now reads the file directly before reopening it through the guest device. Both reads must match each other and the model. The next round checks the file again. A separate APFS test checks both partial blocks of the discard with data and with an existing hole at the far end.

The test counts a request as complete when the child reports it. That can leave one answered request classified as unfinished. Incorrect bytes that happen to match the expected ones can go undetected. On failure, the report includes prior seeds and request counts, relevant discard boundaries and an explanation for up to 24 sectors. It omits the unexpected bytes themselves.

A partly written sector has also turned up in a file in which nobody had punched a hole. So that part doesn't depend on `--return-free-space`.

What this means for files in Android depends on its file system, f2fs, and nobody has tested it in a guest. From reading the Linux 6.18 source, f2fs waits for a file's data before it records an `fsync`, and doesn't wait for data that no app has synced. So such unsynced data is what an unfinished write is most likely to touch.

### Instance storage

Before the first start, choose the [Android storage total](../../Docs/Instances.md#android-storage). The app suggests 64 GB. It allows for the system image and rounds the remaining capacity down to whole GiB for `--data-size-gib N`. The new file is sparse. Android formats it on first boot. A direct engine invocation without this option uses the original `userdata.img` template instead.

Emulatte keeps one folder for each instance, named by a UUID that stays the same through every update. Beside the engine's files it keeps `Instance.json`, its own record of the instance's name, its release and its settings. It keeps no copy of the images. It passes the image folder to the engine, which reads it at the first start only, so the folder can move or go afterwards. Choosing a different image folder asks you to set up a new instance. Choosing the same folder keeps the current instance. To test a rebuilt image at the same path, choose **Set Up Another Android…** first. The app never reads the engine's files. It asks `avo-vmm state`. [Instances and updates in the app](../../Docs/Instances.md) has the details.

At first start the engine copies the eight system images into the instance. It creates a blank data disk for a requested size or uses the ninth image, `userdata.img`, as a template. Later starts use the instance folder.

```text
instance.manifest   which folder starts, and whether an update waits
identity            the instance's seed: 64 hex digits, for this user only
disks-1/            one release: its eight images and the four data disks
  boot.img init_boot.img vendor_boot.img super.img
  vbmeta.img vbmeta_system.img vbmeta_system_dlkm.img vbmeta_vendor_dlkm.img
  userdata.img metadata.img misc.img frp.img
  started           an empty file, there once Android has run from this folder
  ticket            the engine's own. With the manifest it says whether the folder may go
disks-2/            the next release, while an update waits
```

The engine never writes the eight images again. With `avo-vmm-dev` the guest can write `super.img` and `vbmeta.img`. It refuses separate `--userdata` or `--disks` paths. One engine at a time can use an instance. It locks the folder itself and `vm.lock` there, and both locks end with the engine, also when it is killed. So a restore that replaces `vm.lock` under a running engine lets no second engine in. `vm.lock` has to be a regular file with one name. The engine opens no link and no FIFO there, and makes nothing that a link leads to. Stop the VM before backing up the instance, and restore the whole folder together.

**The engine removes a `disks-` folder only if the manifest and the folder both say that it may.** The manifest names a folder as being made before the folder exists, and as going away before it goes, each time with a ticket: a random value that is also in a file in that folder. Only the two together let anything in the folder go, and only after that manifest has been synced to the disk. [One gate for everything that goes](#one-gate-for-everything-that-goes) has the rules. If the sync fails, the folder stays, and the next start tries again. If a `disks-` folder is there that the manifest doesn't account for, or there is no manifest, the instance is damaged and nothing is removed. The same holds for a folder that an older manifest calls unfinished but that Android has run from. So a manifest that got lost, or that a backup put back alone, costs no data. `damaged` never counts as a first start, whatever else is in the folder. A `disks-` folder counts whatever way its number is written, so a `disks-01` beside an instance makes it damaged too.

You can cancel the first start at any point. Until its last step, one rename, there is no instance. The next start makes disks of its own under the next number, and clears what is left once it is through.

Nothing in an instance depends on where its folder is. Move it while the engine is stopped, and ask `state` first: its line ends with `held=yes` while an engine or an update holds the instance.

**An engine uses the path of its instance once.** A start, an `update` and a `--revert` open the folder, lock it, and from then on reach everything through that open folder: the manifest, each `disks-<n>` folder, the disks and images, the mark that Android ran, the logs and their rotation, `bootconfig.txt`, `oemlock_state`, `bluetooth.log`, a `snapshot`, and the recovery request on `misc.img`. Each name is looked up in the folder that is open and never through a link. The folder of the release that starts is opened the same way, once, and stays open.

So when a folder is moved under a running engine, or another instance is put in its place, the engine goes on in the folder it opened. It counts its start there, confirms there and removes the old disks there. Whatever has the path now is not touched, whether it is a folder or a link to one on another volume. A `disks-<n>` name that has become a link is not followed either: the engine removes nothing through it and calls the instance `damaged` at the next look. After `update` and `--revert`, the state line is that of the folder they changed. Before Android starts again after a guest restart, the engine checks that the manifest is the one it wrote last and that the disks it has open still have their name, and ends if not.

**What the engine promises.** It defends an instance against three things:

- a crash or a power cut at any moment;
- the whole instance folder being moved, renamed or replaced, while an engine runs or between runs;
- a `disks-<n>` folder being replaced, removed or added as a unit between two operations of the engine. That includes an instance that was put together by hand or restored in part.

It does not promise to be right while another program changes files inside an instance during one operation of the engine. The engine's locks are the contract. A program that cooperates takes them. One that does not can remove the data itself, and no check in the engine changes that. Within one operation the engine still looks again right before each thing it removes, because that costs nothing.

**The engine removes, empties, renames or overwrites nothing unless it holds the folder open and has it on record.** The manifest records the inode of the instance's own folder and of every `disks-<n>` folder when the engine makes it. Right before each step that destroys something, the engine compares the folder it has open with that record, on the open folder and on the instance's own volume. What fails the comparison stays exactly as it is, and the engine says so with a word of its own:

| Step | What is compared | If it differs |
|---|---|---|
| A start, an `update`, a `--revert`, `state` | The instance's own folder and every release's folder with the record | `state=damaged reason=replaced-disks`, exit 81 `replaced`. Nothing is removed, emptied or written |
| `update-confirm` | The folder Android runs from and the folder that goes, each with the one this engine opened | `error replaced: <reason>`. Still `pending`, nothing removed |
| `--revert`, with or without `--if-unstarted` | Both folders with the record when the command opens them, and again after the old system is verified | Exit 81 `replaced`, or 80 `not-unused` with `--if-unstarted`. Nothing removed |
| Removing a folder that the manifest gave up | The folder under that name, opened through no link, with the record and with its ticket. It is emptied through the open folder, the ticket last, and its name is removed by a call that takes only an empty folder. Before each file that goes, the name has to lead to the folder that is open, the ticket has to be there, the release that stays has to be where the record says, and for `--if-unstarted` no mark that Android ran may have come | `state=damaged reason=leftover-disks leftover=disks-<n>`, exit 81 `leftover`. The folder and the manifest stay. If the release that stays is gone, nothing is removed |
| Taking back a start or an update that is refused | Only the folder that this run made, by the ticket that this run put there. A folder that took the number first makes the creation fail and stays | As above |

A new folder is made under a name of its own, `.disks-<n>.new`, and opened there. It goes on record, gets its ticket, and is then given its name by a rename that replaces nothing. So the engine knows which folder it made, whatever has the name afterwards. A folder under a number that the manifest names, without the ticket, goes only by a call that takes an empty folder. The engine never empties it.

A `leftover` folder uses space until somebody deals with it. The engine never decides that. Move the `disks-<n>` folder out of the instance, or delete it after a look. The next start then drops the mark and goes on. An app can show the folder and offer both.

**The engine takes no instance as it finds it.** A copy or a restore has new inodes, in whole or in part, and so does an instance put together from the folders of two. All of them are `replaced`, whatever their files say, and stay so until [`adopt`](#take-an-instance-as-it-is). That holds for a restore into the same folder too: the engine can't tell it from a swapped folder, and doesn't try.

An instance from an engine before layout 2 has no record. With one release, the first operation that goes ahead puts its folder on record; an operation that is refused leaves the manifest as it was. With an update that waits there are two folders and nothing that says which is whose, so it is `replaced` as well. That can happen once to an instance: when the app, and with it the engine, is updated while an update of Android waits to be confirmed. The app asks, and `adopt` settles it.

Both engines keep the runtime folder open and refuse to use the instance folder or any folder inside it for `--runtime`. The developer engine binds sockets by path because macOS has no bind call relative to an open folder. It removes an old socket through the open folder before binding its replacement. Anything else under that name is an error and stays.

The release engine accepts [connections from the app](#connections-from-the-app). For disposable tests that need named sockets, the [test starter](../../Tests/Acceptance/README.md#use-an-engine-without-named-sockets) opens them and passes connections to the engine.

There is no migration for an instance of an earlier engine, which kept its disks beside the logs. The engine leaves it alone and refuses it.

#### One gate for everything that goes

One function in the engine, `gate` in `instance.rs`, unlinks a file in a release's folder or removes such a folder. Nothing else does. Every path leads through it:

| What leads there | The calls |
|---|---|
| `update-confirm`: the release from before the update goes | `Instance::confirm`, `clear`, `gate` |
| `--revert`: the new release goes because somebody asked | `go_back`, `clear`, `gate` |
| `--revert --if-unstarted`: the same, unasked | `go_back`, `clear`, `gate`, with `unused <n>` in the manifest |
| A first start or an `update` is refused after it made its folder | `undo`, `gate` |
| A start goes ahead after one of the above was cut off by a crash, a kill or a sync that failed | `Instance::begin`, `Instance::ahead`, `clear`, `gate` |
| An `update` is through after the same | `add`, `clear`, `gate` |
| A folder that the manifest names is empty and has no ticket | `gate`, by a call that takes only an empty folder |

You can check that by search. `unlinkat` is in `instance.rs` once, in `Folder::unlink`, and that has these callers:

| Caller | What it can remove |
|---|---|
| `gate` | A file in a release's folder that it has open, on the evidence below |
| `Folder::remove_folder`, from `gate` | A release's folder that is empty, while its name still leads to the folder that is open |
| `Folder::remove_empty`, from `gate` | A folder under a name that the manifest gives up, if it is empty |
| `Folder::remove_folder`, from `prepare` | The instance's own folder, if a first start that is refused made it and it is empty |
| `Folder::remove` | A file in a folder that is no release's: an unfinished copy of the manifest, of a ticket or of the seed (`tidy`), the seed of a copy at `adopt --copy`, after its checks, the manifest of a first start that is refused (`undo`), a `vm.lock` that a refused command made, a socket in the runtime folder, and the unfinished file of a `put` that failed |
| `Folder::make` | The empty folder that it made a moment ago, if it cannot give it its name |

A folder that the engine reached as `disks-<n>` in an instance, or under the name it has while it is made, refuses `remove`, `rename`, `fresh` and `put`. Two functions write in a release's folder without the gate, and both touch only the file `ticket`: `issue` puts it there by `Folder::hand`, and `spend` empties it.

**The evidence.** The gate takes nobody's word. It reads the manifest from the disk when it is called, and removes a folder only if all of this holds then, and again right before each file that goes:

- the manifest is this instance's: its `folder` line is the inode of the folder that the engine has open;
- it lists the folder's number as `making` or `dropping`, with a `ticket` line;
- the folder under that name is on the instance's own volume and is the one on record. A folder that is being made goes on record while it is still empty, and gets its ticket after that. So a ticket alone lets nothing go: a copy of the folder has the same one;
- the file `ticket` in the folder holds the same value;
- the name still leads to the folder that is open, and every release that stays is where the record says;
- for `--if-unstarted`, the manifest says `unused <n>` and the folder has no `started` mark. So the condition holds when a later start goes on with it, too.

A listing does not outlive the folder's absence. Whatever writes a manifest first takes off it every folder that it gives up and that is not there under either of its names. A folder that comes under such a name afterwards need not be the one that went. It can be somebody else's, with their data in it, so it is on no record: the instance is `damaged` with `unknown-disks`, and nothing removes it. A command that is refused wrote nothing, so the listing is as it was, and the engine's own folder is still its own when it is back.

The files go in an order that no volume decides: the disks and images by their names, then the `started` mark, then the ticket, and the folder after that. So a folder that still has all its disks still says whether Android ran from them, and a crash after the ticket leaves an empty folder, which the call for empty folders takes. A folder that is listed and has something in it, but no ticket or another one, is never removed. `state` says `leftover-disks` and names it as it is there. The same goes for something under that name that is no folder, and for a folder that nobody can open.

**A ticket's life.** A ticket is 32 hex digits from the system's random numbers. `issue` writes it beside the folder, syncs it, moves it into the folder by one rename and syncs the folder, before the manifest that lists it is written. If one of those fails, the command fails, and no manifest names that ticket. So a folder has a whole ticket or none, and a manifest on the disk names no ticket that a power cut could still take away. Whatever uses a folder empties its ticket first and syncs that, after everything that could refuse the command and before the first write to a disk. A start does it right before Android runs. `adopt` does it for every folder that the manifest names, also one that it had given up. From then on no manifest lets the folder go, wherever that manifest comes from, because no manifest names an empty ticket. The next time the engine gives the folder up, it gets a new one.

So a confirm or a going back that was cut off is finished later only for a folder that nothing has used since. A folder that went into another instance, was taken there with `adopt`, was written to and came back stays, and the instance is `leftover`. If `adopt` is cut off after it emptied a ticket and before it wrote its record, the instance is as it was, `replaced`, its folders have no ticket, and nothing removes them. `adopt` can be asked again.

A confirm and a going back by hand are a person's decision to discard a release as it is at that moment. Everything that a start writes later is protected.

**Why a ticket names no instance.** The file `ticket` holds the value and nothing else. Three things have to agree before a folder goes, and together they tie the folder to one instance:

1. the folder holds a ticket value;
2. the manifest has the same value on a `ticket` line, for that folder's number and with that folder's inode;
3. the manifest's `folder` line is the inode of the instance folder that the engine has open.

The engine draws a new random value each time it gives a folder up, and writes it into one folder and one manifest. So the questions are how a value gets into another manifest or another folder, and what happens then.

- **The folder is moved into another instance.** That instance's manifest lists the value only if it is a copy of the first one's manifest. A copy has the first instance's `folder` line, so 3 fails, the instance is `replaced` in every state, and nothing is removed. The engine writes an instance's own `folder` line in three places, and none of them brings a ticket from elsewhere: a first start has no folder to give up, `adopt` drops every `ticket` line and empties every ticket, and a manifest of the older layout has none.
- **A copy of the folder takes its place.** The copy has the same ticket and another inode, so 2 fails. The folder stays, and the instance is `leftover`.
- **The whole instance is copied.** The copy has the manifest, the tickets and all new inodes. 3 fails for the copy, and it is `replaced` until `adopt`, which leaves it without a ticket before anything is written there. After that, a folder of the copy in the original fails 2, and a folder of the original in the copy fails 2 as well, whatever their tickets say.
- **A ticket file is copied into a folder.** A value alone lets nothing go: the folder also has to be the one on record under a number that the manifest gives up. If it is, the ticket was that folder's own.

So the name of the instance in the ticket would say again what 2 and 3 check, and it would be a second record of an inode to keep right. [instance_scenarios.json](../../Tests/Acceptance/instance_scenarios.json) has these four cases as scenarios for the engine and the simulator. What this does not cover is the same as for the record itself: a volume that hands out an inode number again after a folder is deleted. APFS does not.

An engine from before layout 2 knows no tickets and empties none. It calls an instance of layout 2 `new-layout` and leaves it alone. It meets one of these folders only if somebody builds an older manifest around it by hand. If that engine then starts Android from a folder that its instance had given up, and the folder is put back, the ticket is still whole and the folder goes. Nothing in the folder says that an older engine used it. Don't run an older engine on folders taken out of an instance.

**A refusal changes nothing.** A command that answers a refusal leaves the manifest, every release's folder with every file in it, and `vm.lock` as they were: the same names, sizes and bytes. That holds for `update`, `--revert` and `adopt` whenever they don't exit with 0, and for a start that ends with 78, 79 or 81 before Android runs. Such a start has written nothing else in the instance's folder either, except `bluetooth.log` if it was given `--bluetooth`. A start that fails with another status before Android runs has made the engine's own files there by then (its logs, `bootconfig.txt` and `oemlock_state`). It leaves `vm.lock` as it found it too, and it has written to no disk of a release: the first write there, which drops a request for recovery that was left on `misc.img`, comes after the last check. It covers the layout of the manifest, the next folder number, a `vm.lock` that the command would have made, the instance's folder if a first start made it, and whatever an earlier command left when it was cut off: a refused command doesn't finish that either. That goes for a folder that was given up and is still there, and for the unfinished copy of a manifest or a ticket beside it (`.instance.manifest` and `.ticket`, with a number after the name if it is taken). A command that goes through removes those copies.

Almost every refusal comes before the first change. A first start and an `update` are the exception. They have to copy the images before they can verify them, because a sparse image is verified as what it unpacks to. If they are refused after that, the gate removes the folder they made, and the manifest gets its old bytes back. A start changes an instance that is there only once every check of it is through, in `Instance::begin`: then it removes what earlier commands gave up, writes a manifest of the older layout anew, and empties the ticket of its disks. The logs that a start writes beside the disks are no part of this promise.

An error that is no refusal, such as a disk that fails in the middle of a write, can leave a change. The next command then finds a manifest that is whole and folders that it accounts for.

#### The state of an instance

```sh
build/Engine/avo-vmm state --instance DIR
```

This prints one line and exits with 0. It starts nothing and changes nothing, so it also works while the engine runs. It opens the folder once and reads everything from there. It keeps no lock. To learn whether somebody holds the instance, it takes a shared lock on the folder and one on `vm.lock`, and lets each go at once. Either says `held=yes`, so a `vm.lock` that a restore replaced hides no engine. It makes no file, follows no link and does not wait at a FIFO. A start that meets that instant tries each lock again for 100 ms before it answers `busy`. It exits with 1 if the folder is not yours with mode 0700, or is a link. Apps ask this and don't read the files.

```text
state=none clone=yes
state=confirmed current=1 label=a91b vbmeta=<64 hex digits> android=17 patch-system=2026-12-05 patch-vendor=2026-12-05 patch-boot=2026-12-05 rollback=1796428801 boot=green key=<64 hex digits> data-size=68719476736 clone=yes
state=pending attempts=1 started=yes current=2 label=5f2c vbmeta=<64 hex digits> android=17 patch-system=2027-01-05 patch-vendor=2027-01-05 patch-boot=2027-01-05 previous=1 previous-label=a91b previous-vbmeta=<64 hex digits> rollback=1796428801 boot=green key=<64 hex digits> data-size=68719476736 clone=yes
state=damaged reason=no-manifest
state=damaged reason=leftover-disks leftover=disks-1
state=damaged reason=replaced-disks current=2 previous=1
state=confirmed current=1 label=a91b ... data-size=68719476736 clone=yes held=yes
```

| State | Meaning | A start |
| --- | --- | --- |
| `none` | No instance. A first start that was cut off counts as this too, as long as its manifest is there | Makes it |
| `confirmed` | An instance | Starts it. The image folder, `--label` and `--data-size-gib` have no effect |
| `pending` | An update waits for `update-confirm` | Starts the new release |
| `old-layout` | From an earlier engine, or what is left of that. The engine goes by `disks.manifest` or a disk image beside the logs | Exit 81 |
| `new-layout` | From a newer engine | Exit 81 |
| `damaged` | The manifest and the folders don't fit together. Restoring the whole instance folder helps, and so does putting the right manifest back | Exit 81 |

A command that ends with 81 removes and changes nothing, like every command that is refused. It makes no `vm.lock` either.

| Key | Meaning |
| --- | --- |
| `current`, `previous` | The numbers of the folders that start now and before the update. `previous`, `previous-label` and `previous-vbmeta` are there only while `pending`. A number is used once. It comes again only if the start or the update that took it was refused and took everything back. With `reason=replaced-disks` the two numbers are there alone, as the manifest names them, so that whoever asks twice sees whether the manifest changed in between. They are missing if the manifest names no release |
| `attempts` | Only while `pending`. Starts of the new release that did not end because somebody asked. A running one counts |
| `started` | Only while `pending`. `no` if Android has certainly never run from the disks of `current`. `yes` if it has, or if there is any doubt. A start that somebody stopped counts here, but not in `attempts` |
| `label` | What `--label` said, or `-` |
| `vbmeta` | The SHA-256 of all vbmeta structs, as Android has it in `ro.boot.vbmeta.digest` |
| `android`, `patch-system`, `patch-vendor`, `patch-boot` | The Android version and security patch levels of `current`, from its signed properties. Not there with `boot=orange`, or if the images don't say all four |
| `rollback` | The highest index that a confirmed release of this instance had. A release with a lower one is refused. Not there with `boot=orange` |
| `boot`, `key` | `green` and the SHA-256 of the public key, or `orange` without a key. Fixed when the instance is made |
| `data-size` | Bytes of `userdata.img` |
| `clone` | Whether the volume can clone files. An instance on one that can't does not update |
| `held` | `yes` at the end of the line while an engine, an `update` or a `--revert` holds the instance. Not there otherwise, and never from an engine that doesn't list `instance-held`. It is true for the moment of the answer |
| `reason` | `no-manifest`, `manifest` for one that is unreadable, `disks` for one that is missing or has another size, `unknown-disks` for a folder the manifest doesn't account for, `replaced-disks` for an instance whose folders are not the ones on record, `leftover-disks` for a folder that the instance gave up and that nothing lets go any more: it is another folder now, or its ticket is gone or another one |
| `leftover` | Only with `reason=leftover-disks`: the name of that folder as the engine saw it in the instance while it made this line. That is `disks-<n>`, or `.disks-<n>.new` for a folder that was left under the name it has while it is made. If more than one folder stands in the way, the key names one: the one with the lowest number, whether it was being made or was given up, and `disks-<n>` before `.disks-<n>.new`. A folder that nobody can open, or that opens and lets nobody look for a name in it (mode 0400), counts as one that stands in the way. The next one shows once that is moved out. The key is missing if neither name is there any more at that moment. It is for showing to a person, and nothing should act on it |

Ignore keys you don't know.

#### instance.manifest

ASCII, one item on a line, a single space between fields, at most 64 KiB. This is for people who look inside. Programs use `state`.

```text
emulatte-instance 2
state pending 1
last 2
folder 1152921500312190161
inode 1 1152921500312190204
inode 2 1152921500312191377
current 2
previous 1
disks 1 a91b 77aa 17 2026-12-05 2026-12-05 2026-12-05
disks 2 5f2c 5b9e 17 2027-01-05 2027-01-05 2027-01-05
boot green 87ce
size userdata.img 68719476736
size metadata.img 67108864
size misc.img 1048576
size frp.img 1048576
rollback 0 1796428801
rollback system_other 1796428801
end 1f0c
```

Digests are cut short here. The first line has the version of the layout. `state` is `new`, `confirmed` or `pending` with the count of `attempts`. `last` is the highest folder number in use. A command that is refused puts it back with the rest of the manifest. `making 2` names a folder that is not finished and `dropping 1` one that is going away. They come after `last`, and the engine may remove those. There can be more than one `making` line: a command makes one folder, and any other is what an earlier command left when it was cut off. `state new` with `making 1` is a first install under way, which the command `state` reports as `none`. `current` and `previous` name the folders, and `previous` is there only while an update waits. A `disks` line has the number, label, vbmeta digest, Android version and the patch levels of system, vendor and boot, or four `-` where the images don't say. The older folder comes first. `boot` is `orange`, or `green` with the digest of the key. `size` has the four data disks in this order. `rollback` has one line for each location. `end` is the SHA-256 of every byte before that line.

`folder` is the inode of the instance's own folder, and each `inode` line that of a `disks-<n>` folder, from when the engine made it. They come with layout 2. The engine reads a manifest of layout 1, which has neither, and writes it as layout 2 at the next start, update or going back. An engine from before layout 2 calls such an instance `new-layout` and leaves it alone, so an instance does not go back to an older engine. `making 2` has an `inode` line of its own as soon as the folder is made, while it is still empty.

`ticket 2 <32 hex digits>` comes after the `inode` lines, one for each folder that `making` or `dropping` names, with the value that the file `ticket` in that folder holds. `unused 2` after those says that `dropping 2` is a going back that nobody asked for. See [One gate for everything that goes](#one-gate-for-everything-that-goes). A manifest of layout 1 has neither.

The engine takes a manifest only if it would write the same bytes itself. So a wrong sum, a missing line, a line it doesn't know and a number written another way all mean `damaged`. So do an Android version with anything but digits and dots, a patch level that is no date and a rollback location with anything but letters, digits and `_`. A higher version in the first line means `new-layout`. The engine replaces the file with a synced copy and one rename, and never edits it.

#### What Android can tell one instance by

Each instance has a seed: 32 random bytes in the file `identity` in its folder, mode `0600`, as 64 hex digits and a newline. The engine makes these from it, each as a hash of the seed and a label of its own, so one of them says nothing about another and none is a part of the seed:

| Android sees | From | Who can read it |
| --- | --- | --- |
| The serial number, `ro.serialno`: 12 letters and digits | `androidboot.serialno` | System and privileged apps, `adb`, and key attestation. An ordinary app gets `unknown` |
| The address of each of the three network cards | The cards themselves | Android's system. The addresses never leave the Mac: the guest is behind the engine's own network |
| Two bytes of `wlan0`'s address | `androidboot.wifi_mac_prefix`, a number up to 65535 | Android's system. An ordinary app gets a placeholder |

Nothing of this comes from the Mac: not its serial number, its hardware addresses or its name. Engines without `instance-identity` gave every instance the serial `AVO00001`, the prefix `5554` and the same three addresses.

- **When it is made.** The first start that goes ahead writes the file, whole or not at all, before anything says that Android ran: before the `started` mark and before an update's `attempts` goes up. A start that is refused or cut off before that has written none. A start that cannot write it, on a full disk for one, ends with an error that names the file, has run nothing, and does not count against an update that waits.
- **An instance from an earlier engine** gets one at its next start, so its serial number and addresses change once. The engine's log says so: `[vmm] instance: identity: new: …`. It says the same after somebody removed the file and after `adopt --copy`, because it cannot tell the three apart.
- **What keeps it.** Every later start, `update`, `--revert`, `update-confirm` and `adopt` leave the file as it is, and so does every command that is refused. An instance that was moved or restored is the device that it was.
- **What gives a new one.** A new instance. The app has no other way to start Android afresh, so that is also a reset. And `adopt --copy`, below, for an instance that is a copy of another one that goes on living.
- **What a copy still shares.** Android keeps identifiers of its own on the data disk: the Android ID, its keys, and what apps and account services stored. A copy has all of them. `adopt --copy` makes it another device with the same Android on it.
- **Where it is said.** Nowhere but in that file. `state` and the manifest say nothing of it, and `bootconfig.txt` beside the logs names the two bootconfig values without saying them. Whether Android prints the serial number into `kernel.log` or `console.log` has not been checked.

**A file that holds no seed is replaced, and never silently.** A file of another length, with other characters than 64 lower-case hex digits and a newline, or with a seed of all zeros is not refused. These identifiers guard nothing, and an Android that never starts again would be the worse loss. The start that goes ahead writes a new seed over it, so Android has another serial number and other addresses from then on. The log says `[vmm] instance: identity: replaced: …` with the word `length`, `digits` or `zero`, and the event stream carries the line `identity replaced` for that run, also to a subscriber that comes later, for an app to show once.

**What is no file of its own stops every start** until somebody moves it: a folder, a link, a file with a second name, or a file this user may not read under the name `identity`. The error names the file, `identity in the instance: …`, and nothing is changed, also not at a first start.

**The modem's IMEI is the same in every instance, on every Mac: `867400022047199`.** It is the one that Cuttlefish's modem simulator answers. The engine does not give each instance its own, for two reasons. An IMEI starts with a type allocation code that only the GSMA's reporting bodies hand out, and the codes for test equipment go to manufacturers too, one each ([GSMA TS.06](https://imeidb.gsma.com/imei/resources/documents/TS.06%20v27.0.pdf), section 9: "Only OEMs can request Test TAC", "Test IMEI shall not be duplicated"). Emulatte holds none, so any other value would be made up, and could be somebody's phone. 3GPP TS 23.003, clause 6.2.1 and annex B, says how the digits are laid out and checked, and reserves nothing. Nor can the modem have none: the image's radio service takes any answer that is no IMEI for a broken modem and connects again. Privileged apps and Settings can read it, and an ordinary app cannot. Calls and SMS fail here anyway, so an image without telephony would need no modem and have no IMEI. Whether Android 17 runs without it is a question for the image.

The names of the display, the input devices and the cameras are the product's, and the same for everybody.

#### Take an instance as it is

```sh
build/Engine/avo-vmm adopt [--copy] --instance DIR --avb-key FILE [--avb-min-rollback INDEX]
```

`adopt` puts the instance's own folder and the folder of each release on record, whichever folders those are. Nothing else does that. Use it only with an engine that lists `instance-adopt`, with a stopped engine, and only after a person has said that this is their instance: the engine can't know. An app shows where the folder is and what `state` would say, asks, and then calls it.

It checks first what can be checked, and changes nothing if one of these fails, also no ticket:

- the manifest is of this engine's layouts and fits the folders that are there (81 with `damaged`, `old-layout` or `new-layout`);
- every disk is there at its size (81 `damaged`);
- the boot state and key are the instance's (79);
- the images of each release are signed with the key and are the release that the manifest names (78).

An instance that an engine, an `update` or a `--revert` holds is not taken: `adopt` takes both of the instance's locks itself, and answers 81 `busy` while Android runs or anything else works on the instance. That goes for a first start that is still making its disks, too. Without a holder, a folder with no release in it answers 81 `none`.

What is no refusal ends `adopt` with 80 and `error: update: io: <reason>`, as it ends `update` and `--revert`: a folder that others can open, a link where the folder should be, a `vm.lock` that is no regular file, or a disk that fails. The first three are met before anything is written.

The developer engine has no key, and `adopt` there has a defined answer too. It checks the manifest, the disks and the boot state, which has to be the developer's own, and that the images of each release have the vbmeta digest that the manifest names. It cannot say who made those images, as it cannot at a start. It ignores `--avb-key` and `--avb-min-rollback`. An instance of the release engine answers 79 there, as at a start.

Then it empties the ticket in every folder that the manifest names, writes the manifest in layout 2 and prints the new `state` line. A folder that the manifest had given up is on no record afterwards, and has neither a ticket line nor a ticket. The engine keeps it, and the instance is `leftover` until somebody moves that folder out. An instance that is already on record prints its state and changes nothing but the manifest's bytes.

**`adopt --copy` is for a copy of an instance whose original goes on living.** Use it only with an engine that lists `instance-identity`. It makes every check above, then removes the copy's `identity` file, and only then does the rest, so the next start gives the copy a serial number and addresses of its own. Without the word the file stays. The engine cannot tell a copy from a restore or a move: all three are a folder that is not the one on record. Only whoever made the copy knows, so an app says `--copy` for its own duplicate command and never for an instance it merely found. Wherever the command is cut off, a copy that still has the original's seed is still on no record and starts nothing. Asking again finishes it. A refusal removes nothing.

Two copies made outside the app, a duplicate in the Finder or a backup restored twice, share a seed, and the engine does not notice. It looks at one instance at a time.

#### Update an instance

```sh
build/Engine/avo-vmm update IMAGES --instance DIR --avb-key FILE [--label TEXT] [--avb-min-rollback INDEX]
build/Engine/avo-vmm update --revert [--if-unstarted N] --instance DIR --avb-key FILE [--avb-min-rollback INDEX]
```

The developer engine refuses updates because it does not verify image signatures.

The first puts a new release into an instance and keeps its data. The second goes back to the release from before. Both need a stopped engine, and print the new `state` line last. You can end them at any time and look at `state` afterwards. A folder that an update left when it was cut off stays until a start or an update gets through, and counts against the room on the volume until then. The package's `userdata.img` is never used for an existing instance.

An update makes a new folder with the new images and clones of the data disks. The new Android runs on the clones, and the old folder stays as it was until the update is confirmed. So going forward and going back are one rename of the manifest each. A crash leaves the instance in one state or the other. The volume has to be able to clone files, as APFS can.

While an update is pending, the engine works like this.

- It adds 1 to `attempts` after all its checks, right before Android runs. It takes that back if the start ends because somebody asked. That is `SIGTERM`, the end of the parent process, or Android powering itself off.
- It does not raise the rollback indexes. A first install has them from its first manifest, and an update from its confirm.
- A guest restart always ends the engine with 77, also without `--exit-on-reboot`.
- A request to erase the data ends it with 82 instead of 76. **Never erase the data of a pending instance.** The old data is untouched, so offer to go back instead.
- Android's writes take new space, because the old disks keep theirs.

`update-confirm <current>` on the app's control connection ends the update. Send it once the guest service has answered `image.info` with the fingerprint of the new release. The service starts after the first unlock, so a person at the lock screen has not failed. [Milestones](#milestones) don't confirm anything.

| State | Answer |
| --- | --- |
| `pending`, right number | `ok`. The new state is on the disk. The engine raises the rollback indexes in the same step, then deletes the old folder. There is no way back |
| `confirmed`, right number | `ok`. Nothing changes, so sending it twice is safe |
| `pending`, right number, before Android runs | `error Android has not started from these disks yet`. The socket listens before the start counts. The engine takes a confirm once the folder is marked and the start is counted on the disk. A start that failed at one of those stays unconfirmed. Nothing changes, and the old folder stays. Send it again once Android runs |
| `pending`, right number, before Android reached its data | `error no data milestone: <reason>`. The engine waits for [`milestone data`](#milestones) of this boot: Android itself says that init got as far as its data disk. A processor that runs proves nothing, because it counts as running before its first instruction. `start` comes before Android touches its data, and `boot` can come after the app has its own proof, so neither is used. An image that sends no milestones never gets past this. Its update can't be confirmed, the old release stays, and `--revert` still works |
| `pending`, right number, a `disks-` folder is another one than at the start | `error replaced: <reason>`. The folder Android runs from, or the one that would go, is not the folder this engine opened. Nothing is removed. Stop Android and look at the instance |
| Another number | `error the current disks are 3` |
| The manifest can't be written | `error not saved: <reason>`. Still `pending`, and Android goes on. Try again. If the new manifest reached the disk and only the sync after it failed, the answer is `ok`, because the next start would go by the disk. The old folder stays until a sync has worked, in this engine or at the next start: until then a power cut can bring the manifest from before back |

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

Until a person sets them, the app gives Android one virtual CPU for each of the Mac's performance cores, at least 4 and at most the hypervisor's maximum, and a quarter of the Mac's memory in whole GiB, at least 4096 MiB and at most 16384 MiB. A saved value of 4 CPUs or 4096 MiB with no record of who chose it follows the Mac too. Typing the number the Mac would give, or emptying the field, follows the Mac again. Unless memory is returned with `--return-free-memory`, Android keeps every page it has used, so expect the whole amount to stay in use. The app starts with a 720 × 1280 display and software rendering. A new configuration uses the highest reported refresh rate among the Mac's screens, within the supported range. If no screen reports a rate, it starts at 60 Hz. The saved setting applies to all guest displays. The app passes `--no-microphone` to the engine.

| Setting | Accepted |
| --- | --- |
| Virtual CPUs | 1 to the hypervisor's maximum on this Mac |
| Memory | Up to this Mac's physical memory |
| Memory with a GPU renderer | Also at most 30,720 MiB |
| Display width and height | 64 to 8192 pixels each |
| Refresh rate | 24 to 240 Hz |
| `instance.manifest` | 64 KiB. A real one is under 1 KiB |
| `--label` | 128 characters |
| `--avb-min-rollback` | A whole number up to 2^64 - 1. 0 if not given |
| Tries for each of the two instance locks at a start | 20, 5 ms apart, because `state` holds a shared lock on each for the instant of its question. `busy` comes after 100 ms at the folder's lock, or 200 ms if only `vm.lock` is taken |
| Looks at a manifest that keeps changing | 64. Then `state` exits with 1 and a start with an error |
| Words in `instance.manifest` | An Android version of up to 32 digits and dots, patch levels as `YYYY-MM-DD`, rollback locations of up to 64 letters, digits and `_` |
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

To keep local paths out of the binaries, the engine script remaps the user's home directory, Cargo home and temporary directory. It skips this if you set `RUSTC_WRAPPER`. The renderer script remaps its work directory for gfxstream only and sets no remap flags for the loader or MoltenVK.

## Test status

On 28 December 2026 we repeated the [signed update check](../../Tests/Acceptance/README.md#check-data-across-a-signed-update) on an M3 Pro. The release engine and gfxstream renderer came from the ad hoc build at `930d6629`. The [test starter](../../Tests/Acceptance/engine_starter.py) at `314c37c3` supplied the connections. We used four virtual CPUs, 4096 MiB of RAM and a 57 GiB sparse data disk.

Android build `17174557.1` stored a three-byte file. The pending update to `17174557.2` grew it to 11 bytes. Reverting restored the original size. Updating again, confirming and restarting preserved the larger size. The rollback index rose from 1796428801 to 1796428802 on confirmation. The service reported the file name and size. We didn't read the contents.

On a sixth boot we ended three successive leases for window 3. Each control stream closed, including when the client left before reading the second reply. The manager's original connection still answered and Android still listed 11 launchable activities. These images use guest service `ac00caf7`, which lacks `window-port`, so we couldn't check the window's guest stream. All six boots reported `boot=green`, reached all four [milestones](#milestones) and powered off cleanly.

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

An ARM64 Linux diagnostic booted the Android 17 r2 4 KiB kernel, version 6.18.32, with a test init program. On an M3 Pro it exchanged requests over virtio-vsock and registered keyboard, touch and controller events. Three KMS displays produced distinct red, green and blue pixels in the host frame rings with gfxstream. The surviving displays retained the expected colours after a resize and unplug. This exercises the display transport. In a separate [Android run](../../README.md#lab-runs-on-26-december-2026), SuperTuxKart reached its control selector. That run did not measure frame rate.

The same kernel ran patches 0015 and 0017 with its own `virtio-media` and `virtio_balloon` drivers. The test program made the camera provider's calls and found the right direction on both cameras. For memory, three threads took and freed up to 300 MiB each for a minute while 9.9 GiB went back to the Mac. All pages held what was written, and all new ones were zero. [check.py](../../Tests/KernelGuest/README.md#check-the-engine) repeats both checks. It also starts, reopens, damages and repairs an instance, and checks the milestones.

## Before sharing anything

Keep these builds local. Don't commit them, redistribute them or swap in Avo release binaries.

The [engine notice](../../ThirdParty/AvoEngine/README.md) explains the mixed licences. Avo's root licence covers the two Vulkan layer files under Apache 2.0. Avo's notice and Cargo manifests declare BSD 3-Clause for the engine crates, but the archive lacks the full BSD text and a separate engine copyright line. The packaged BSD text uses the standard SPDX wording and the copyright in Avo's notice. Confirm this attribution and review the dependency and renderer notices before distributing a binary.
