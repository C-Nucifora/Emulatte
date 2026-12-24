# Verified boot review rig

This folder holds the tools and results of a review of `0025-harden-by-verifying-images-before-boot.patch`. The findings are in [REPORT.md](REPORT.md). The fixes are in [fixes](fixes), one diff per finding.

The engine builds only on a Mac. The rig runs its `avb.rs` on Linux instead, so the checks need no Mac, no hypervisor and no Android image.

## What is here

| Path | What it is |
| --- | --- |
| `setup.sh` | Fetches the pinned engine source, applies the patch series, and fills a work folder outside the repository |
| `port/` | A crate that builds the engine's `avb.rs`, `android.rs` and `sparse.rs` as they are. `apple.rs` answers the CommonCrypto, Core Foundation and Security calls with OpenSSL. `review.rs` is copied in as a child module of `avb`, for the command line and the fuzz targets |
| `port/fuzz/` | Three `cargo fuzz` targets |
| `rig/run.py` | The campaign: changes a signed image set and compares the engine with its oracles |
| `rig/avbrig.py` | Image set, keys, the engine process and the oracles |
| `rig/liblp.py` | A model of how Android 17 reads the partition table in `super`, written from `liblp/reader.cpp` and `fs_mgr_dm_linear.cpp` at `android-17.0.0_r2` |
| `findings/` | One script per finding. Each builds its input and prints what the engine does |
| `fixes/` | One diff per finding against the patched source, each with a test |

No binary, key or image is kept here. `setup.sh` fetches `avbtool.py` from AOSP by commit and checks its SHA-256. The rig makes its test keys with `openssl genrsa` in the work folder.

## How close the port is to the engine

`setup.sh` changes two things in `avb.rs`. It drops the two `#[link(... kind = "framework")]` lines, and it appends `pub mod review;`. It stops if it does not find exactly those two lines. `avb/tests.rs` is unchanged, so the patch's own tests run here.

What differs is the crypto library. OpenSSL verifies the RSA signatures and computes SHA-256 and SHA-512 where the engine uses Security.framework and CommonCrypto. The checklist in the report covers what that leaves open.

The whole engine also type checks on Linux for `aarch64-apple-darwin`, because `cargo check` needs no linker. The `vmm` build script calls Apple's clang, so the check needs a stand-in that writes an empty layer file. The fixes that touch `cuttlefish.rs` and `main.rs` were checked that way. They were not run.

## Run it

You need Rust 1.88 or later, a C linker, OpenSSL 3, Python 3.9 or later, and the `openssl`, `patch`, `curl` and `git` commands. The first run needs the network.

```sh
work=$(mktemp -d)
Tools/Engine/avb-review/setup.sh "$work"
(cd "$work/port" && cargo test && cargo build --release)

ulimit -v 3145728
python3 -B Tools/Engine/avb-review/rig/run.py "$work"
for script in Tools/Engine/avb-review/findings/0*.py; do python3 -B "$script" "$work"; done
```

`run.py` exits 0 when nothing unexpected turned up. It counts what the review already reported under its finding number. Number 7 is the signed changes that the engine leaves to Android on purpose. The report lists them.

To check the fixes, use a second work folder.

```sh
Tools/Engine/avb-review/setup.sh "$fixed" --fixes
(cd "$fixed/port" && cargo test && cargo build --release)
python3 -B Tools/Engine/avb-review/rig/run.py "$fixed" --fixed
```

With `--fixed`, a known finding fails the run too, except number 7. The finding scripts print `fine` for every case except the first of `05-rollback.py`, which only the app can close. See the report.

Once the author folds the diffs into the patch, they no longer apply. Delete `fixes/` then, and run without `--fixes` and with `--fixed`.

### On a machine without a compiler or OpenSSL headers

The review machine had neither. These settings got it running.

```sh
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=/path/to/cc   # a wrapper around `zig cc`
export AVB_REVIEW_LIBCRYPTO=/usr/lib/x86_64-linux-gnu/libcrypto.so.3
export CARGO_TARGET_DIR=/path/outside/the/work/folder             # optional
```

If `curl`, `git` or `cargo` cannot reach the network there, unset `HTTPS_PROXY`, `https_proxy`, `ALL_PROXY` and `all_proxy` for that command.

## What the campaign does

It builds a small signed image set with `avbtool`: `vbmeta` with chains to `boot`, `init_boot` and `vbmeta_system`, a hash for `vendor_boot`, hash trees for `system` and `system_other`, and a `super` with both copies of its table. The whole set is about 3.5 MiB.

An attacker's change keeps no signature right. The engine must refuse it, or start exactly what the unchanged set starts. For a changed `super`, the model in `liblp.py` says which bytes Android would map as `system_b`, and those must be the signed ones.

A signer's change is signed again with the test key. If the engine accepts it, `avbtool verify_image` must accept it too. Where the engine refuses and `avbtool` accepts, the run counts it by partition and word. `engine.py` from the release image branch is asked as well, and every disagreement is counted.

| Group | Cases |
| --- | --- |
| One bit flipped: every byte of the vbmeta images, every byte of each struct behind a footer, each footer, both copies of the tables, and a sample of the rest | about 20,000 |
| Every number of every header and footer set to limit values, unsigned | about 2,200 |
| Truncated, extended and missing files | 90 |
| Structs and files signed by the same key in each other's place | 29 |
| Every number of the geometry and the tables of `super`, with right checksums, in the first copy alone and with another table in the second | about 1,200 |
| Every number of every header and descriptor, signed again | about 3,100 |
| Descriptors added, dropped, doubled and reordered. Other keys and algorithm numbers | about 70 |
| Two or three of the above at once, chosen by `--seed` | `--random`, 2,000 unless told |
| A pipe, a folder, a link, a device and a huge hole in place of each image | 27 |

`--kind attacker` or `--kind signer` runs one kind alone. `--only TEXT` runs the cases whose label has that text.

## Limits

Every process of the rig gets 3 GiB of address space, and one engine process runs at a time. A case that hits the limit ends the engine with an abort, and the run reports it as `died` with its label.

| Setting | Was | Is | Why |
| --- | --- | --- | --- |
| Address space of `run.py` and of each engine process (`avbrig.LIMIT`) | none | 3 GiB | A first version of `run.py` kept every case's images alive and took 19.8 GB. 3 GiB holds the engine's own 2 GiB limit for an image |
| Engine processes at once | 1 | 1 | Stated, since the limit above is per process |
| Time for one answer in `serve` mode | none | 20 s | A pipe in place of an image makes the unfixed engine wait for ever |
| Time for one special file case | none | 8 s | The same |
| Time for one `avbtool` answer (`avbtool_says`) | none | 3 s | `avbtool` hashes whatever size a signed descriptor names, in Python. The unchanged set takes it 0.3 s. A case that runs out of time counts as refused by `avbtool` |
| Bytes of one partition in `liblp.py` (`MODEL_MAX`) | none | 64 MiB | The model builds the partition in memory. A larger one is counted as not modelled, never as safe |
| Fuzz scratch folder | `/dev/shm` | the temporary folder, or `AVB_REVIEW_SCRATCH` | Files of a few KiB, kept off memory-backed storage on request |

The image sizes are small on purpose. The checks depend on structure. The few cases about the limits themselves use holes on disk, never byte strings in Python.

## Fuzzing

`avb-check fuzz TARGET SECONDS SEED` is a small mutating fuzzer inside the port. It needs nothing but the release build, and the same seed gives the same inputs.

The `cargo fuzz` targets need a nightly toolchain and a C++ compiler. Run one job, with a memory limit and an input length that fits the small images.

```sh
cd "$work/port"
target/release/avb-check seeds super corpus/super
cargo +nightly fuzz run -s none super corpus/super -- -rss_limit_mb=3072 -max_len=4096 -max_total_time=300
```

| Target | Input | What runs |
| --- | --- | --- |
| `unsigned` | Bytes an attacker can write without the key | `Vbmeta::verify`, `behind_footer`, `Descriptor::all` and `Rollback::read` with `raise` |
| `signed` | Header bytes and descriptors, which the target signs | The whole of `verify`, against small images on disk |
| `super` | The table descriptors and the tables, which the target seals with right checksums | The whole of `verify_system_other` |

The report says how long each ran and what it covered.

## In CI

Two parts are cheap and give the same answer every time. Timings are from the review machine, six cores.

| Step | Time | What it catches |
| --- | --- | --- |
| `setup.sh`, then `cargo test` in the port | 8 s | The patch's own `avb` tests on Linux, on every push |
| The five finding scripts | 2 s | The findings coming back |
| `cargo check --target aarch64-apple-darwin -p avo-vmm --tests` with a stand-in build script | 4 s after the crates download | Type errors in the engine before the Mac job starts |
| `run.py --kind attacker --random 0 --no-mirror` | 80 s | A change that makes the engine accept a damaged set |

To wire the first two, add a step to the Linux job after checkout. The runner image has Rust, a C compiler and `libssl-dev`, so no setting is needed.

```sh
Tools/Engine/avb-review/setup.sh "$RUNNER_TEMP/avb"
(cd "$RUNNER_TEMP/avb/port" && cargo test && cargo build --release)
for script in Tools/Engine/avb-review/findings/0[1-4]*.py; do python3 -B "$script" "$RUNNER_TEMP/avb"; done
```

The scripts exit 1 while the engine has the finding, so wire them after the fixes are in the patch. `setup.sh` downloads the engine archive (7.6 MB) and `avbtool.py`. Cache `downloads/` and `tools/` by the pins in `avo-source.sh` and `setup.sh`. The signer campaign and the fuzz targets take minutes and belong in a job that runs on demand.

This review did not touch `.github/workflows`.
