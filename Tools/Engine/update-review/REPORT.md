# Review of instances, updates and verified boot in the engine

Reviewed: the engine series on `origin/main` at `236018a7`, patches 0029 (layout), 0030 (milestones), 0031 (updates), 0038 (`--if-unstarted`) and 0044 (verified boot), against the contract text for instances and updates.

Line numbers are in `engine/hvf/vmm/src` after all 44 patches, before any fix.

## Verdict

The layout does what the contract's bold rule asks. I found no way to make the engine remove or overwrite data disks through its own folder. Every crash point of a first start, an update, a confirm and a revert leaves one whole state. A damaged manifest always ends in `damaged`.

It is not ready to ship because of finding 1. The engine holds its lock on a file but goes by the folder's path for its whole life. If the app moves a folder that an engine still holds and puts another instance at that path, the old engine writes its manifest into the new instance, and a confirm removes the new instance's disks. That is the case question 16 asks about. Fixes 02 and 09 close it.

The other findings are smaller. None loses data on a path an app following the README takes.

## How sure each finding is

**Proven** means a test in `tests/review.rs` fails on the series as it is and passes with the fix. The tests run the engine's own `instance.rs` on Linux. `setup.sh` adds one line to it, `use crate::shim as libc;`, and `port/src/shim.rs` answers `clonefile`, `copyfile`, `getattrlist` and CommonCrypto's SHA-256. A clone there is a copy that keeps the holes. So these runs show which files the engine makes, removes and renames, and in which order. They say nothing about APFS.

**Read in the source** means I could not run it here.

`cuttlefish.rs`, `control.rs` and `avb.rs` did not run in this review. The whole engine with all nine fixes type checks for `aarch64-apple-darwin`.

## Findings, by severity

| # | Finding | What is lost | Status | Fix |
| --- | --- | --- | --- | --- |
| 1 | An engine whose folder was moved writes and removes at the old path | Another instance's manifest, and with a confirm its data disks | Proven | 02, 09 |
| 2 | A replaced `vm.lock` lets a second engine in | Two engines write the same data disks | Proven | 02 |
| 3 | `update-confirm` is accepted before Android runs | The way back, and one release of rollback protection | Proven | 01 |
| 4 | A confirm can answer `not saved` when the disk has it | The way back, after the app was told it is still there | Read in the source | 08 |
| 5 | A `disks-` folder with its number written another way is overlooked | Nothing. `state` says `none` or `confirmed` where the contract says `damaged` | Proven | 03 |
| 6 | The manifest takes words that `state` cannot print safely | Nothing. A line a program could misparse | Proven | 04 |
| 7 | A refused start or update makes `vm.lock` | Nothing. The contract says nothing changes | Proven | 05 |
| 8 | A look at a manifest that keeps changing never ends | Nothing. `state` waits for ever | Read in the source | 07 |

### 1. An engine whose folder was moved writes and removes at the old path

`Instance` keeps `folder: PathBuf` (`instance.rs:620`) and a lock on `vm.lock`. The lock follows the file when the folder is renamed. Every later write goes by the path: `Held::change` (`instance.rs:642`), `clear` (`instance.rs:949`) and `mark_started` (`instance.rs:1073`).

How to reach it, with a pending update:

1. An engine runs the new release. `attempts` is 1.
2. The app crashes. The engine lives on for about 30 seconds.
3. The new app moves the instance folder aside and puts another instance at the same path. Its own locks allow that.
4. The old engine notices its parent is gone and calls `asked_to_stop`. That takes its start out of `attempts`, which is a manifest write (`instance.rs:695` to `701`).

The test `what_a_moved_folder_costs_today` prints what happens to the instance that is now at that path:

```text
the other instance: state=confirmed current=1 label=first
after the engine's stop: state=damaged reason=disks
a confirm for the engine's update: Ok(())
then: state=damaged reason=disks folders []
```

After step 4 the other instance has the old engine's manifest. It is `damaged`, its data is still there, and its own manifest is gone. If the old engine then gets `update-confirm`, it writes `dropping 1` and removes `disks-1` of the other instance. That is all of its data.

Without an update waiting, the engine writes no manifest while it runs, so only the lesser effects remain: log files at the old path, and after a guest restart a start from whatever disks are there.

Fix 09 compares the folder it locked with what the path leads to now, by device and inode, before `begin`, `asked_to_stop` and `confirm`. It needs the folder handle that fix 02 adds. A rename between the check and the write still gets through. Closing that for good means `openat` on the folder handle for every file, which is a larger change.

Fix 06 is the other half. See question 16.

### 2. A replaced `vm.lock` lets a second engine in

`lock` opens `vm.lock`, makes it if it is missing, and locks that file (`instance.rs:584` to `596`). If something removes or replaces the file while an engine runs, the next engine makes and locks a new one. Both then write the same `userdata.img`.

A restore of the instance folder does this, since restore tools replace files by rename. So does anything that tidies the folder. The README says to stop the VM first, and nothing enforces it.

Test: `a_replaced_lock_file_lets_no_second_engine_in`. Fix 02 locks the folder itself as well. No file in it can stand in for it, and the lock goes along when the folder moves.

**Check on a Mac before taking it.** `flock` on a folder works on Linux, where the test ran. I believe it does on APFS and did not run it there.

### 3. `update-confirm` is accepted before Android runs

`boot` starts the control socket at `cuttlefish.rs:1051` and counts the start with `instance.begin` at `cuttlefish.rs:1109`. Between the two, `confirm` (`instance.rs:704`) finds `running` empty. It writes `confirmed`, raises no index, and removes the old folder.

`what_an_early_confirm_does_today` prints the result for an update from index 7 to 8:

```text
confirm before begin: Ok(())
state: state=confirmed current=2 ... rollback=7 ...
folders: [2]
```

The old release is gone before the new one ran a single instruction, and the instance still accepts a release with index 7.

An app that waits for `image.info` cannot send it that early. An app that reconnects after a crash and acts on what it knew before can. Fix 01 answers `error Android has not started from these disks yet` until `begin` came.

### 4. A confirm can answer `not saved` when the disk has it

`Manifest::write` renames and then syncs the folder (`instance.rs:386` to `388`). If the rename works and the sync fails, `Held::change` returns the error and keeps the old manifest in memory (`instance.rs:645`). The app gets `error not saved`, which the README explains as "still pending". The disk says `confirmed` with `dropping`. If the engine is killed before its next manifest write, the next start removes the old folder.

I could not make a sync fail after a good rename, so this is read in the source. Fix 08 reads the manifest back after a failed write and goes by what is there.

### 5. A `disks-` folder with its number written another way is overlooked

`numbers` (`instance.rs:413`) parses the digits after `disks-` as a number. `disks-01` counts as 1, which the manifest knows, though the engine's folder is `disks-1`. `disks-4294967296` does not parse and counts as nothing.

- No manifest and a folder `disks-4294967296`: `state=none`, and a start makes a new instance beside it. The contract says `damaged` never counts as a first start.
- An instance and a folder `disks-01` beside it: `state=confirmed`.

The engine never makes such names and never removes such a folder. Test: `a_disks_folder_under_another_spelling_is_not_overlooked`. Fix 03 counts every such name as a folder no manifest names.

### 6. The manifest takes words that `state` cannot print safely

`Release::parse` (`instance.rs:269`) checks the label and the digest. It takes the Android version, the three patch levels and each rollback location as any bytes without a space. The sum and the round trip through `text` do not help, because they hold for such a manifest too. `state` then prints, for one example:

```text
state=confirmed current=1 label=first vbmeta=... android=17=x patch-system=2026-12-05 ...
```

A tab, a carriage return in the middle of a word, U+2028 and an empty word get through the same way.

The engine never writes such a manifest. `avb.rs:330` to `333` takes only digits and dots for the version and `YYYY-MM-DD` for the dates. So this needs a manifest made by hand with a right sum, which the contract puts out of scope. I report it because the parser is the last check before a program reads the line. Test: `a_manifest_holds_only_words_that_state_can_print`. Fix 04 applies the rules of `avb.rs` in the parser.

### 7. A refused start or update makes `vm.lock`

`prepare` and `open` take the lock before they look at the instance (`instance.rs:602`, `741`). So a start of an instance that is `damaged`, `old-layout` or `new-layout`, and an `update` of any of them, leaves a new `vm.lock` in a folder that had none. The contract and the README's exit table say nothing was changed.

The engine's own tests miss it because they put a `vm.lock` there first (`instance/tests.rs:464`). Test: `a_refused_start_leaves_no_lock_file`. Fix 05 looks once before the lock and once under it.

### 8. A look at a manifest that keeps changing never ends

`settled` reads the manifest, judges, and reads again until two reads agree (`instance.rs:491` to `501`). Something that rewrites the file in a loop keeps `state` and every start in that loop. The contract says `state` waits for nobody. An engine changes the manifest a handful of times in its life. Fix 07 gives up after 64 rounds with an error, which `state` turns into exit 1.

## What I attacked and found sound

The numbers are the items of the two briefs.

**1. The bold rule.** `fs::remove_file` and `fs::remove_dir` appear in `clear` and for the manifest's own temporary file, and nowhere else. `clear` runs on the folders a manifest names as `making` or `dropping`. Every error path that calls it with a manifest from memory does so under the lock, for a folder that this process made after the disk named it. Nothing truncates or renames over a disk. Every file in a new folder is made with `create_new`, `clonefile` or `copyfile` with `COPYFILE_EXCL`. The one write to an existing disk outside Android is `clear_recovery_request`, 2048 bytes of `misc.img`.

**2. Crash safety.** The engine's tests cut a first start at each of its 24 changes, an update at 22, a first start of the new release at 6, a confirm at 27 and a revert at 23, then cut the clean-up again. All pass here. They model a process that dies. For a power cut I read the order of syncs: each new file, its folder and the instance folder are synced before the manifest names them, and a removal is synced before the manifest forgets the folder. Rust's `sync_all` is `fcntl(F_FULLFSYNC)` on macOS (`library/std/src/sys/fs/unix.rs`), so these reach the disk. I found no gap. Nobody has pulled the plug.

**3. The manifest as hostile input.** `a_damaged_manifest_costs_nothing` damages a pending manifest 4,000 ways without fixing its sum: flipped bits, cut and doubled lines, numbers at their limits. Every one gives `damaged`, or `new-layout` when the first line's number went up. After each, a start, an update and both kinds of revert are refused and no file changes. `the_parser_takes_its_own_text_and_nothing_else` runs 300,000 more through the parser with the sum made right. No panic, and what it takes has numbers that are distinct and in range. A manifest over 64 KiB, a folder, a pipe or a link in its place is `damaged` without being read. `last 4294967295` gives an error at the next folder and no wrap (`the_last_number_is_the_last`). A link in place of `disks-<n>` or of a disk is `damaged`, and nothing behind it is touched (`links_are_not_followed`).

**4. `state`.** It opens files to read and nothing else. Findings 6 and 8 are its two weak points.

**5. A first start cut off.** Covered by the crash test. `state new` with `making 1` is `none`. The same with a `started` mark in the folder is `damaged`.

**6. Old and new layout.** Both are found before any write except the lock file of finding 7.

**7. Milestones.** Read in the source, `milestones.rs`. A line counts only if the whole message after the kernel's stamp is the milestone. The buffer holds 161 bytes at most, so a flood costs nothing. A line split across writes is put together. Each boot makes its own sticky events, so a restart starts over. One note: a root process in the guest that can write to the console device can print such a line itself. The engine decides nothing by milestones, and an app should not either.

**9. `update`.** The new folder is named in the manifest before it exists, and verified after it is filled, from the copy that will run. The data disks are synced, then cloned with `clonefile` and never copied. A clone is a file of its own with one link, so the check for whole folders holds. The reserve is 2 GiB plus the bytes of images that cannot be cloned. `older` compares the version as numbers and the dates as text, and refuses images that do not say what they are. The lock keeps a second update and a start out, but for finding 2.

**10. `--revert` and `--if-unstarted`.** A plain revert works whenever the state is `pending`, as the contract says. `--if-unstarted N` is an added, narrower form: it goes back only if `current` is N, `attempts` is 0, there is no `started` mark and the folder is whole, all under the lock. `begin` makes the mark and syncs it before it counts the start, and Android runs after both. So whenever Android ran, the mark is there. I found no way to get `started=no` for disks that ran, short of deleting the mark by hand, which the README names.

**11. `update-confirm`.** The rollback indexes, `dropping` and the end of `pending` go into one manifest and one rename. A crash after it leaves `confirmed` with a folder that the next start removes. A wrong number changes nothing. The old folder is not in use while the guest writes, so removing it then is safe. Findings 3 and 4 are the exceptions.

**12. `attempts` and exit 82.** `begin` adds 1 after verification and right before Android runs. `SIGTERM`, the parent's end and a power-off take it back. A guest restart while pending always ends with 77 and stays counted. A wipe request made during a pending boot gives 82.

**13. Verified boot.** Read in the source, not run.

| From the earlier review | On `main` |
| --- | --- |
| Fix 01, both copies of the table | In, as written (`avb.rs:671`, `685`) |
| Fix 02, one entry per name | In, as written (`avb.rs:712` to `717`) |
| Fix 03, extents inside the image | In, as written (`avb.rs:727` to `728`) |
| Fix 04, memory within limits | Half. Images are opened without waiting and read up to their limit. `system_other` is not hashed as a stream: its signed part is read whole, up to 2 GiB, and kept for the life of the engine |
| Fix 05, rollback record | Replaced. The indexes live in the manifest and rise only at a confirm or a first install. A shared location keeps its highest index |
| Fix 06, the floor | In, as `--avb-min-rollback` (`avb.rs:352`) |
| Fix 07, header checks | In, as written (`avb.rs:246`) |
| F6, `system_other` read after the check | Closed another way. The table copies and the signed part of `system_other` are served from memory (`pinned`), and overlapping pieces are refused |

`matches_super` is new. At a first install, an update and a revert it reads the top block of each partition's hash tree from `super.img` and compares it with the signed root. That tells a folder mixed from two releases before it runs. It is not checked at a plain start. There dm-verity finds it and the engine exits with 78.

Still open from the earlier review: kernel command line descriptors are passed over, and the memory for `system_other` on the real image is not measured.

## Questions

### 15. What a plain start does after exit 76

It drops the request and starts Android with its data untouched. `clear_recovery_request` runs before every boot (`cuttlefish.rs:775`). If `misc.img` holds a `boot-recovery` command, it writes zeros over the first 2048 bytes and logs `dropping a recovery request left on misc`.

The engine has no code that erases the data of an existing instance. Disks are made only when the state is `none`, and folders are removed only as the manifest says. So a start after 76 cannot erase anything, whatever the app asked or did not ask. If Android's data is really broken, it will ask again and the engine will exit with 76 again. Erasing is the app's act, by removing the instance.

### 16. Whether anything without a lock can tell that `vm.lock` is held

No. `state` does not look at the lock, and `busy` comes only from a start or an update. Finding 1 shows what a rename under a live engine costs.

The smallest change is fix 06, 25 lines. `state` appends `held=yes` while an engine or an update holds the instance, and nothing otherwise. It asks by taking a shared lock on `vm.lock` and dropping it at once, and it makes no file. Two things to decide before taking it:

- It bends the contract's "takes no lock". A start that meets the question in that instant would see `busy`, so the fix lets a start try for 100 ms before it gives up.
- An older engine also prints no `held`, so it needs a feature word.

The answer is about one moment. It tells the app that the engine from before its crash is gone. It does not keep a later start out, which the app's own locks do. Take fix 09 as well, so that a rename that happens anyway costs nothing.

### 17. Who may connect to `control.sock` and `vsock.sock`

Today the engine checks nothing about the process at the other end of either socket when it connects. Read in the source.

| What | Where | Patch |
| --- | --- | --- |
| The runtime folder must be the user's, mode 0700 | `cuttlefish.rs:827` | 0012 |
| New sockets and logs get mode 0600 through `umask(077)` | `cuttlefish.rs:809` to `815` | 0028 |
| `control.sock`: accept, then run commands. No look at the peer | `control.rs:710` to `740` | |
| `vsock.sock`: accept, read a `CONNECT` line. No look at the peer | `virtio/vsock.rs:212` to `258` | |
| One command, `surface-enable`, reads the peer's audit token and requires the same user | `virtio/gpu/surfaces/ffi.rs:19` to `32`, used at `surfaces.rs:294` | 0018, 0022 |

So other users are kept out by the file system, and any program of the same user can connect to both. On `control.sock` that means touches, keys, pause, and `update-confirm`, which removes the release from before an update. The audit token in `surface-enable` is there to name the process whose windows get the surfaces. It is no gate.

The strongest check before a signing identity exists, in order of strength:

1. **No names at all.** The app makes socket pairs and hands the engine its ends at start, as inherited descriptors. Further connections travel over the first one with `SCM_RIGHTS`. A program that was not given a descriptor has nothing to connect to. This needs no identity and no peer check. It changes how the app and the engine start.
2. **The parent only.** Keep the sockets and accept a connection only if the peer's audit token names the engine's parent. `Peer::of` already reads the token with `LOCAL_PEERTOKEN`. The engine already ends when its parent does, so the parent's pid cannot be reused while it matters. That is about 30 lines in the two accept loops, the modem's and the console's. It fits only if the process that starts the engine is also the one that connects. I did not read the app, so I do not know that.
3. **A code hash.** The app passes its own cdhash at start, and the engine compares the peer's through `csops_audittoken`. An ad hoc signature has a cdhash too. This allows helper processes, and it is the step that a team identifier replaces later.

Any of these means little if a same-user program can get into the app's process. That needs the hardened runtime and library validation on the app, which an ad hoc signature can carry.

How far the code is: the token reading exists and is used for one command. Nothing is checked at accept. Option 2 is a small patch. A check of who signed the peer cannot be written before the identity exists.

## Where the README on `main` differs from the contract

**Added without the contract.**

- `started=yes|no` in the `pending` line of `state`.
- `update --revert --if-unstarted N`, the word `not-unused` for exit 80, and the feature word `guarded-revert`.
- A table that tells the app what to do after each exit code of a pending start, including when to go back without asking.
- `Tools/Engine/contract.json` and the section "Check the engine contract".
- Limits: 1 MiB for the top block of a hash tree, 32 characters for the Android version, 2 GiB for the signed part of `system_other`, kept in memory.
- `no-space` also covers a disk that ran full during the copy. `io` got advice about the folder's owner and mode.

**Changed.**

- The milestones mean less. `start` is second-stage init with the vendor's scripts loaded, not "started init". `data` is "reached `post-fs-data`, after it tried to mount the data disk. It doesn't prove that this worked", where the contract says "opened and mounted the data disk". `boot` adds that the person's storage can still be locked. An app that took `data` as proof that the old data opened would be wrong.
- `old-layout` no longer says "Offer to remove it".
- `--revert` now says it needs the person's yes. The contract says "safe at any time" and that an app should offer it.

**Missing.**

- The whole section on the format of `instance.manifest`. The format is only in the code.
- "Nothing in an instance depends on where its folder is. It can be moved while the engine is stopped."
- "`damaged` never counts as a first start, whatever else is in the folder."
- "It does not raise the rollback indexes" in the list for a pending update. The Verified boot section says where the indexes come from, and not this.
- In the `damaged` row: that restoring the whole folder or the right manifest helps, and that nothing is removed or changed. The second is in the exit table.
- That `--avb-min-rollback` is 0 if not given.
- For `clone=no`: "Such an instance can't update."
- For `rollback`: "A release with a lower one is refused."

The correction about `\n` after the closing quote of each milestone line is in.

## The fixes

Nine diffs in `fixes/`, against the patched tree. Apply them in name order with `patch -p1`. They touch `instance.rs` only. With all nine, the engine's instance tests and the review's pass here, 46 of 46, and the engine type checks for macOS.

| Diff | Finding | Lines |
| --- | --- | --- |
| 01 confirm needs a start | 3 | 11 |
| 02 lock the folder too | 2, and needed by 09 | 25 |
| 03 every spelling of a disks folder | 5 | 8 |
| 04 words that state can print | 6 | 17 |
| 05 refuse before the lock | 7 | 6 |
| 06 state says held | Question 16 | 25 |
| 07 a look ends | 8 | 5 |
| 08 the disk decides what was saved | 4 | 9 |
| 09 write only into the held folder | 1 | 16 |

Three change behaviour that the contract describes, so they are the author's call: 01 adds an answer to `update-confirm`, 02 adds a second lock, and 06 adds a key to `state` and a shared lock of an instant.

Limits these fixes add:

| Setting | Was | Is | Why |
| --- | --- | --- | --- |
| Rounds of a look at a changing manifest | No limit | 64 | Finding 8 |
| Time a start tries for the lock | One try | 20 tries, 5 ms apart | So the question of fix 06 never costs a start |
| Length of a rollback location in the manifest | Any | 64 characters of `A-Z a-z 0-9 _` | Finding 6. The engine writes numbers and `system_other` |
| Android version and patch levels in the manifest | Any word | As `avb.rs` takes them: 32 digits and dots, `YYYY-MM-DD` | Finding 6 |

## Run it again

You need Rust 1.89 or later, a C linker, and the network for the first run.

```sh
work=$(mktemp -d)
Tools/Engine/update-review/setup.sh "$work"            # add --fixes for the fixed tree
cd "$work/port"
ulimit -v 3145728
cargo test -- --test-threads=1 --skip a_child_on_its_way
cargo test what_ -- --ignored --nocapture               # prints what findings 1 and 3 do today
```

On the series as it is, 39 tests pass and 7 fail: one for each of findings 1, 2, 3, 5, 6 and 7, and the one for `held`. With `--fixes`, 46 pass.

Two things are Linux's and not the engine's. `a_child_on_its_way_does_not_keep_the_instance` needs `O_CLOFORK`, which only macOS has, and it disturbs the test after it. The tests share lock state through child processes, so they run one at a time.

## What I could not examine from here

- **APFS.** `clonefile`, `F_FULLFSYNC`, `flock` on a folder, and what a power cut leaves.
- **The running engine.** The order of `control.sock` and `begin` in time, the exit codes, the parent watch.
- **`avb.rs` on `main`.** Read, not run. The earlier review's rig was not rebuilt for it.
- **The app.** Who starts the engine, who connects to it, and when it moves a folder.

## Checklist for a Mac

1. Run the instance tests with `tests/review.rs` added, before and after the fixes.
2. Fix 02: two engines on one instance get `busy` from the folder lock on APFS, and a start still works after the folder was renamed.
3. Finding 1 on a real engine: start a pending instance, kill the app, rename the folder and put another instance at its path, then let the engine end. Look at the manifest of the instance that is there now.
4. Finding 3: send `update-confirm` the moment `control.sock` appears.
5. Fix 06: run `state` in a loop while starting the engine 100 times. No start may answer `busy`.
6. `update` on a volume without clones, such as an exFAT disk image, gives `no-clone`. On APFS the clones take no space until Android writes.
7. Pull the power during an update and during a confirm, if a machine can be spared for it.
8. The memory of the engine with the real image's `system_other` pinned.
9. Question 17: connect to `control.sock` and `vsock.sock` from a program the app did not start.
