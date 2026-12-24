# Review of verified boot in the engine

Reviewed: `Tools/Engine/patches/0025-harden-by-verifying-images-before-boot.patch` on `origin/work/mac-engine-4` at `f8b624c`, with the engine source at the pin in `avo-source.sh`.

Line numbers are in `engine/hvf/vmm/src` after the patch series, before any fix.

## Verdict

Do not ship the patch as it is. Two findings let the attacker of the brief get their own bytes into the partition that the engine's `system_other` check exists to protect. Both are a static change to `super.img`. Neither needs the key or a race. Fixes 01 and 02 close both and are small.

Everything that carries a signature held. No bit flip, truncation, swapped struct or changed header or footer field got an unsigned byte of `boot`, `init_boot`, `vendor_boot` or of a vbmeta struct accepted. The weak part is what no signature covers: the partition table in `super`, the rollback record, and the kind and length of the files.

## How sure each finding is

**Proven** means a script in `findings/` builds the input and the engine's own `avb.rs`, built on Linux, does what the finding says. **Read in code** means I found it by reading and could not run it here.

What Android does with a changed `super` comes from a model I wrote from the AOSP source at `android-17.0.0_r2` (`rig/liblp.py`). No guest booted in this review. Item 2 of the checklist at the end is the test on a real guest.

## Findings, by what the attacker gains

| Rank | Finding | Gain | Status | Fix |
| --- | --- | --- | --- | --- |
| 1 | F1. The engine checks one partition table and Android uses the other | Their bytes as `system_other`, copied as app code on first boot | Proven | 01 |
| 2 | F2. Two entries named `system_b` | The same | Proven | 02 |
| 3 | F6. `system_other` is checked at start and read minutes later from a file that can still change | The same, with a write at the right time | Read in code | None here |
| 4 | F5. An older signed set starts after a newer one ran | Rollback | Proven | 05, 06 |
| 5 | F3. An extent length that wraps makes the engine panic | The engine ends with status 101 | Proven | 03 |
| 6 | F4. A file's length or kind decides the engine's memory and its wait | 2 GiB or more of memory, or a start that never ends | Proven | 04 |
| 7 | F7. Two header checks of libavb are missing | None. A set the engine accepts and Android's init refuses | Proven, needs the key | 07 |
| 8 | F8. State outside verified boot that Android acts on | Unknown | Read in code, not examined | None |

### F1. The engine checks one partition table and Android uses the other

`super.img` holds two copies of its geometry and two of each slot's table. `logical_partition` (`avb.rs:486`) reads the first copy of each. It checks the magic numbers, the major version and the checksums.

Android reads the first copy too, and turns to the second when it refuses the first (`ReadMetadata` in `liblp/reader.cpp`). It refuses much more than a wrong checksum: a minor version above 2, a header size that does not fit the version, a table with no group or no block device, an attribute bit it has no name for, a group index out of range.

- **The attacker** writes a first copy that still points `system_b` at the signed bytes and has one of those properties. They write a second copy that points `system_b` at their own bytes. They recompute the SHA-256 checksums, which have no key.
- **The engine** accepts. The vbmeta digest is the one of the untouched set.
- **Android** maps their bytes as `system_b`. AOSP's `fstab.postinstall` has no `avb_keys`, so cppreopts mounts it without dm-verity on first boot and copies compiled app code out of it.
- **It should** refuse a `super` whose copies differ.

`findings/01-backup-table.py` shows five variants. The campaign found 188 such cases, through other fields too.

Fix 01 requires both copies of the geometry and of slot 0's table to be the same bytes. Then Android's choice cannot matter, whatever its rules are. I chose that over repeating liblp's checks in Rust, which would break the next time liblp changes. Real images pass: `lpmake` writes identical copies.

### F2. Two entries named `system_b`

`logical_partition` takes the first entry with that name (`avb.rs:517`). If it has no extents, the partition counts as absent and the start goes on (`avb.rs:447`).

Android's `CreateLogicalPartitions` (`fs_mgr_dm_linear.cpp`) passes over an entry with no extents and one marked disabled, and maps the next entry of that name.

- **The attacker** puts an empty or disabled `system_b` first and a second `system_b` with their bytes after it. Both copies of the table say the same, so fix 01 alone does not stop this.
- **The engine** accepts.
- **Android** maps the second entry.
- **It should** refuse a table with more than one entry of that name.

`findings/02-two-entries.py` shows both variants. A plain duplicate without either trick is safe, because Android refuses to make two devices with one name.

Fix 02 refuses more than one entry named `system_b`.

### F6. `system_other` is checked at start and read later

`verify_start` (`cuttlefish.rs:377`) checks `super.img` through one open file. `composite_disk` (`cuttlefish.rs:337`) then names the path again and `CompositeDisk::new` opens it with a plain `open` (`disk.rs:99` to `102`), which follows links. The same holds for `vbmeta.img` and the images in the image folder.

For most images this gap does no harm, and I checked each one:

- `boot`, `init_boot` and `vendor_boot` run from the bytes the engine hashed, in memory.
- Every vbmeta struct is bound by the digest in the boot configuration. Android's init compares it and stops on a mismatch while the device is locked (`AvbHandle::Open` in `libfs_avb/fs_avb.cpp`).
- Partitions with a hash tree are checked by dm-verity at each read, against roots from those structs.

`system_other` is the exception. Nothing checks it after the start. Android reads it during its first boot, minutes later. Whoever swaps the path between check and open, or writes into the file after the check, gets their bytes copied. Handing the guest the same descriptor closes the swap but not a write into the same file.

I have no diff for this, because each way out changes more than `avb.rs`:

1. Ship no `system_other`. The engine already starts such an image. Android then compiles those apps itself on first boot. This removes the only partition that nothing checks at read time, and with it F1 and F2 as attacks.
2. Serve `system_b`'s extents from memory the engine verified. It costs the partition's size in RAM for the first boot.
3. Serve every read-only image from a private APFS clone that the engine made, unlinked and then verified. The window shrinks to the moment between clone and unlink.

I recommend 1 if first boot stays fast enough, else 2.

### F5. An older signed set starts after a newer one ran

`findings/05-rollback.py` signs two sets with indexes 7 and 6, runs the newer one, and then gets the older one accepted in three ways.

- **Delete `avb.rollback`.** The README says so. By the brief's own rule the attacker wins, and nothing kept in the instance folder can change that.
- **Name each location a second time with index 0.** `Rollback::read` collects the lines into a map and the last one wins (`avb.rs:310`).
- **Put a folder named `.avb.rollback` there before the first start.** `raise` cannot write (`avb.rs:326`), `accept_rollback` logs it and Android runs on (`cuttlefish.rs:400`). The record never exists.

Two smaller things in the same code. `check` overwrites the index of a location that two structs share, so the later and lower one is kept (`avb.rs:335`). libavb keeps the higher. And `read` follows a link and waits on a pipe.

Fix 05 makes the record a plain file that names each location once, keeps the highest index of a shared location, writes it through a new file and syncs it, and ends the start when it cannot be saved (exit 78, `rollback`). That last part changes behaviour: a start with a full disk now ends at the first logcat line. It is the author's call.

Fix 06 is the answer to the deleted record: `--avb-min-rollback INDEX`, a floor that the app passes from its signed bundle. The release flow already gives every struct of a release one index, so the app knows it. An image older than the app's own is then refused whatever the instance folder says. It changes the contract with the app, so it is also the author's call. Without it, rollback protection does not hold against this attacker.

### F3. An extent length that wraps makes the engine panic

`verify_system_other` adds an extent's length to the bytes read so far: `start as u64 + len` (`avb.rs:441`). A second extent of 2^55 - 1 sectors is 2^64 - 512 bytes. The sum wraps, the 2 GiB check passes, `resize` shrinks the buffer (`avb.rs:444`) and the next slice panics. The release profile has no overflow checks, so it gets that far.

The engine's panic hook ends the process with status 101. Android does not start. I could not find where the app reads the engine's exit status on this branch, so I do not know if it starts the engine again.

`findings/03-extent-wrap.py` builds it. Fix 03 checks each extent for wrap and against the image's length before any memory is set aside.

### F4. A file's length or kind decides the engine's memory and its wait

Measured with one engine process under a 3 GiB address space limit (`findings/04-memory-and-waits.py`).

| Input | Engine as patched | With fix 04 |
| --- | --- | --- |
| `system_b` is one extent of 2 GiB in a 3 MiB `super.img` | 2053 MiB, 1.3 s, then refused | 19 MiB, refused |
| `vbmeta.img` is a 2.5 GiB hole | 2563 MiB, 1.9 s, then `too large` | 19 MiB, refused |
| `boot.img` is a 2.5 GiB hole | 2565 MiB, then `too large` | 19 MiB, `too large` |
| `vbmeta.img` or `boot.img` is a link to `/dev/zero` | 2051 MiB, until the limit refused more | 19 MiB, refused |
| Any of the five images is a pipe | Waits for ever | Refused at once |

Three causes:

- `read` loads the whole file with `std::fs::read` (`avb.rs:356`) and looks at the 2 GiB limit afterwards (`avb.rs:358`). For a vbmeta image it then uses at most 64 KiB.
- `verify_system_other` holds all of `system_b` in one buffer (`avb.rs:438` to `446`). It sets the memory aside before it reads, so the file need not be that long. With extents that repeat, a small real file makes a 2 GiB partition too.
- Opening a pipe to read waits for a writer.

On a person's Mac that memory competes with Android's own. With a 1 TiB hole the allocation failed here because of the limit. What macOS does without one is item 6 of the checklist.

Fix 04 opens images without waiting, refuses what is not a plain file, looks at the length first, and reads only the first 64 KiB of a vbmeta image. It hashes `system_b` as a stream: one megabyte in memory, plus 32 bytes for each 4 KiB block of the size the signed descriptor names. An unsigned table can no longer make the engine hash more than that size.

### F7. Two header checks of libavb are missing

libavb refuses a vbmeta header whose key metadata lies outside the auxiliary block, and one whose release string has no zero byte at its end (`avb_vbmeta_image.c`). The engine checks neither. Only the key's owner can sign such a struct, and Android's init would then stop. Fix 07 adds both.

### F8. State outside verified boot that Android acts on

The same attacker can write `metadata.img`, `misc.img` and `userdata.img`. I read enough of the boot path to list what to look at, and examined none of it.

- First-stage init boots a Dynamic System Update when `/metadata/gsi/dsu` says so, with keys from `/avb/*.avbpubkey` in the ramdisk.
- Virtual A/B state in `/metadata/ota` makes init map snapshots. dm-verity sits above them, so content should still be checked.
- The release README says its `init` is the `userdebug` one and reads `/data/local.prop`.
- KeyMint runs inside the guest, so the keys of the data disk are not out of this attacker's reach.

## Where the code is right

Each line names an item of the brief.

- **Lengths, offsets and counts in a vbmeta struct.** All go through `Data::range` and `checked_add`. 2.0 million fuzz runs on bytes an attacker controls and 209,000 on signed nonsense, no panic.
- **Algorithm and key size.** Algorithm 0 is `unsigned`. The key's size must be the algorithm's. Numbers above 6 are `malformed`, which includes the ML-DSA algorithms of AVB 1.4.
- **Key comparison.** Whole bytes (`avb.rs:227`), for the top struct and for each chain.
- **Chains.** The key must match, location 0 is refused, a chain inside a chained struct is refused, flags must be zero. A chain that names `vbmeta` loops nowhere, because chains go one level deep.
- **A partition both chained and described.** Every hash that names it must match.
- **Hash against hash tree.** The engine hashes `boot`, `init_boot` and `vendor_boot` and runs those bytes. Android's kernel checks the trees with roots and salts from structs that the digest binds.
- **Structs signed by the same key in each other's place.** 26 of 29 swaps are refused. The other three put the struct of `boot`, `init_boot` or `system_other` in place of `vbmeta_system`. The engine accepts them, as libavb and avbtool do, since a chain names a key and not a content. Android then finds no hash tree for `system` and stops (`SetUpAvbHashtree` in `fs_avb.cpp` fails without a descriptor). That holds as long as the fstab marks every such partition for verified boot. Item 9 of the checklist.
- **Footers.** Unsigned, and they can only point at a struct that is then verified.
- **Rollback indexes that wrap.** No arithmetic on them, only comparison.
- **Extents that overlap a verified partition.** Harmless. The engine hashes the bytes the table names, and dm-verity checks the other partition through its own mapping.

## Differences from libavb and avbtool

The signer campaign changed every number and descriptor, signed again with the test key: 3,474 cases.

**The engine accepts and `avbtool verify_image` refuses: 203 cases, all in four groups.**

- Fields of a hash tree descriptor for a partition under dm-verity (`image_size`, `tree_offset`, `tree_size`, the lengths). The engine does not look at those trees. Android does.
- `tree_offset` and `tree_size` of `system_other`. The engine computes the tree itself and ignores the stored one.
- Property descriptors with wrong lengths. libavb ignores them too.
- A hash name with bytes after its zero. libavb compares C strings, as the engine does.

None is reachable without the key. Outside these, the engine and `avbtool` agreed on all 880 accepted cases.

**The engine refuses and avbtool accepts.**

| The engine's word | The change | libavb in Android 17 |
| --- | --- | --- |
| `flags` | Any flag in any struct | Takes the top struct's flags as its off switches, refuses them in a chained one |
| `unsigned` | Algorithm 0 | Refuses on a locked device |
| `unsigned` | No hash descriptor for `boot`, `init_boot` or `vendor_boot` | Passes over a partition nobody names |
| `unsigned` | `system_other` with two trees, or a tree for another name | Not its concern |
| `malformed` | Minor version above 3 | Accepts 4 |
| `malformed` | A hash tree with unequal block sizes or a dm-verity version other than 1 | Accepts |
| `malformed` | A chain at location 0 | Refuses too |
| `key` | A chain with an empty key | Refuses too |

All are stricter on purpose or equal. One to remember: `AVB_MINOR` is 3 and Android 17's libavb is 1.4. An image signed with ML-DSA would need the engine to learn it.

**What libavb honours and the engine ignores.** Kernel command line descriptors. libavb appends them to the kernel's arguments. The engine passes over them, with a comment that our images have none. Item 13 of the checklist.

**Bytes no signature covers.** The padding after the hash and signature inside a struct, 32 bytes in each of the four structs the digest covers. A flip there changes the vbmeta digest and nothing else. The engine, libavb and avbtool all accept it (128 cases).

**`engine.py` on `work/release-image-2`.** It agrees with the engine as patched on every attacker case. It has F1 and F2 as well: with the fixes, the engine refuses 982 cases that `engine.py` accepts. It needs the rules of fixes 01 and 02. Its three stricter rules showed up as expected: one rollback index everywhere, a location of its own for each chain, and a `system_other` that must be there.

## What ran

| Run | Cases | Time | Result |
| --- | --- | --- | --- |
| Attacker campaign, engine as patched, seed 1 | 24,613 | 138 s | F1 188, F2 2, F3 1, nothing else unexpected |
| The same with fixes 01 to 06 | 24,613 | 101 s | Nothing |
| Special files, engine as patched | 27 | | 5 waits, 2 over 2 GiB |
| The same with the fixes | 27 | | Nothing |
| Signer campaign, engine as patched, seed 1 | 3,474 | 476 s | The differences above |
| The module's tests with all seven fixes | 21 | 1 s | Pass. 14 are the patch's own |
| `cargo check` of the engine for `aarch64-apple-darwin` with all fixes | | 4 s | No error, no warning |

The runner peaked at 49 MiB for the attacker campaign and 454 MiB for the signer one, where `avbtool` runs inside it.

**Fuzzing.** `cargo fuzz` runs on Linux. Each run was one job with `-rss_limit_mb=3072`.

| Target | Engine | Time | Runs | Result |
| --- | --- | --- | --- | --- |
| `super` | As patched | 180 s | 157,539 | No crash. Resident memory reached 2009 MiB, which is F4 |
| `super` | Fixed | 180 s | 2,462,882 | No crash, 30 MiB |
| `unsigned` | Fixed | 180 s | 2,039,303 | No crash, 30 MiB |
| `signed` | Fixed | 180 s | 209,473 | No crash. 348 MiB, which the target's own signing leaks |

The three corpora together reach 75.9 % of the lines of the fixed `avb.rs` (362 of 477) and 72.5 % of its regions. Nine minutes is a short run. The fuzzer did not find F3 in three minutes. The campaign's limit values did.

Not reached by the fuzz targets: the end of `verify` after a chained struct is accepted, and the streamed hash of `system_other`. The targets make a new key in each process, so a seed's chained key never matches. The module's tests and the campaign's accepted cases run those paths. I did not measure their coverage.

Before the restart, the port's own small fuzzer ran 20 s per target on the engine as patched: 16.4 million runs on `unsigned`, 26,000 on `signed`, 487,000 on `super`, no panic.

## The fixes

Seven diffs in `fixes/`, against the patched source. Apply them in name order with `patch -p1`. Each adds a test to `avb/tests.rs` in the style of the ones there.

| Diff | Files | Test |
| --- | --- | --- |
| 01 both copies of the table | `avb.rs`, `tests.rs` | `android_finds_the_same_table_in_both_copies` |
| 02 one entry per name | `avb.rs`, `tests.rs` | `one_name_is_one_partition` |
| 03 extents inside the image | `avb.rs`, `tests.rs` | `an_extent_stays_inside_the_image` |
| 04 memory within limits | `avb.rs`, `tests.rs` | `a_file_decides_neither_the_memory_nor_the_wait` |
| 05 rollback record | `avb.rs`, `tests.rs`, `cuttlefish.rs` | `the_record_of_what_ran_is_a_plain_file_that_says_one_thing` |
| 06 rollback floor | `avb.rs`, `tests.rs`, `cuttlefish.rs`, `main.rs` | `a_deleted_record_does_not_bring_an_older_release_back`, and lines in the flag test |
| 07 header checks of libavb | `avb.rs`, `tests.rs` | `what_libavb_refuses_in_a_header_is_refused_here` |

What the author should know before folding them in:

- **What ran and what did not.** The `avb.rs` and `tests.rs` parts ran here, with OpenSSL. The `cuttlefish.rs` and `main.rs` parts were type checked for macOS and never ran.
- **Changes to existing tests.** Fix 01 makes the test helper `super_image` write both copies, and `nonsense_is_refused_without_a_panic` copy its changed table to the second place. Fix 04 changes `tree_root` to read from a stream, so `tree_of` calls it another way. Fix 07 gives the test `Struct` a `header` field.
- **`libc`.** Fixes 04 and 05 use `libc::O_NONBLOCK`, `O_NOFOLLOW` and `mkfifo`. The engine already depends on `libc`.
- **Words.** A `super` with differing copies, a second `system_b` or an extent outside the image is `super: malformed`. A pipe or device in an image's place is `missing`. A record that cannot be saved is `vbmeta: rollback`. No new word.
- **`Tools/Engine/README.md`** needs the new flag, the new meaning of the vbmeta limit, and the exit on an unsaved record.

Limits these fixes change in the engine:

| Limit | Was | Is | Why |
| --- | --- | --- | --- |
| Bytes read of a `vbmeta*` image | The whole file, refused above 2 GiB | The first 64 KiB | libavb reads no more, and the rest was never used |
| Memory for `system_b` | Its whole length, up to 2 GiB | 1 MiB, plus 32 bytes per 4 KiB block of the signed size. 16 MiB at 2 GiB | The length comes from an unsigned table |
| Bytes of `system_b` that are hashed | Its whole length as the table gives it | The size in the signed descriptor | The same |
| Size of `avb.rollback` | None | 64 KiB | The real record is seven short lines |
| Copies of the table in `super` | The first is read | Both must be the same | F1 |
| Entries named `system_b` | The first is taken | More than one is refused | F2 |
| Lowest rollback index | 0 | `--avb-min-rollback`, 0 if not given | F5 |

No timeout is added to the engine.

## What I could not examine from here

- **Apple's crypto.** The port verifies signatures with OpenSSL. Security.framework's handling of odd signatures and keys is untested.
- **Everything in `cuttlefish.rs` and `disk.rs` at run time.** The order of checks at a real start, the composite disk, the dm-verity watch, the exit statuses.
- **A booted guest.** What Android maps and mounts is from reading its source.
- **The real release image.** The rig uses its own small set. I did not have a `player-*` folder.
- **The app.** How it reads exit statuses and what it does after 101 or a start that never ends.
- **F8**, as said.

## Checklist for the device agents

1. Run the `avb` tests on a Mac, the patch's and the seven new ones. They use Security.framework there.
2. F1 and F2 on a guest. Build the `super` of `findings/01-backup-table.py` and `02-two-entries.py` from a real image. Before the fixes, confirm with `dmctl table system_b` or `lpdump` that Android maps the other table or the second entry. After the fixes, confirm exit 78 with `super: malformed`.
3. Confirm that the release image's `fstab.postinstall` has no `avb_keys`, that `/postinstall` mounts without dm-verity on first boot, and what cppreopts copies from it.
4. F6. After the line `[vmm] verified boot:` and before the first boot finishes, write into `system_b`'s extent in the instance's `super.img`. See whether the copied files carry the change.
5. Exit statuses. The app must treat 78, 79, 101 and a start that never ends as failures, and must not start the engine again in a loop. Before fix 04, a pipe named `boot.img` in the image folder is a quick test of the last.
6. Before fix 04, a 1 TiB hole as `vbmeta.img` on macOS: does `std::fs::read` get the memory, and what happens to the Mac. After it, the engine's memory should not move.
7. Signatures on Security.framework, each must be refused: a signature one byte short and one byte long, a signature with the modulus added to it, and one whose padding has fewer `ff` bytes with other bytes after the digest. Also an RSAPublicKey with bytes after its end.
8. Flip one byte of the padding after the signature in the instance's `vbmeta.img`. The engine and Android should accept it with another digest. Confirm that the data disk still opens. If it does not, the attacker can lock a person out of their data with one byte.
9. dm-verity. Every mounted read-only partition has a verity device, and the fstab gives each of them the `avb` flag. Put `boot`'s struct in place of `vbmeta_system.img`: the engine accepts it, and Android must then stop for want of a hash tree for `system`. Overwrite a block and its error correction data: the kernel log gets `dm-verity device corrupted` and the engine exits 78 with `super: hash`.
10. F8. Look in the release ramdisk for `/avb/*.avbpubkey`. Try `/metadata/gsi/dsu/booted` on a copy of an instance. Try a `/data/local.prop`.
11. `avb.rollback` after a first start holds seven lines. With fix 05, a folder named `.avb.rollback` gives exit 78. With fix 06, a deleted record and an older set give exit 78 when the app passes the floor.
12. Time and memory of the `system_other` check on the real image at every start, before and after fix 04.
13. `avbtool info_image` on every vbmeta of the release shows no kernel command line descriptor.
14. `--init-boot FILE`. The engine verifies `FILE` and the guest's `init_boot` partition is the image folder's. Android's digest check should then fail. Decide whether the release engine takes the flag at all.
15. An image whose size is not a multiple of 4 KiB. The composite disk rounds the partition up, so the engine finds the footer at the end of the file and Android looks at the end of the partition.
