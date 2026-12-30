# Hole punching on a real Mac

[punch_lab.py](punch_lab.py) starts a disposable Android guest with `--return-free-space`. It checks the files it keeps and the file system after writes and deletes. Space recovery stays off by default.

The lab recorded four dry runs through a read-only loop on a Mac, plain and forced on fresh and used data. The direct scan below still needs a real guest run. The [Linux tests](test_punch_lab.py) use stand-ins and cannot show whether punching holes is safe.

Run repeated forced kills only on disposable GitHub-hosted Macs. Keep them off personal Macs and self-hosted runners.

## What you need

- An Apple Silicon Mac with an APFS disk. By default a run stops when less than 20 GB are free.
- `avo-vmm-dev` with the discard and punch counters through `disk.discard_outside` in `stats`.
- An image from [remix.py](../../Android/Image/remix/README.md). It is a `userdebug` build, and the checks need `adb root`. Never put personal data in this Android.
- `adb` from platform-tools that know `--one-device`.
- Python 3.9 or later, as in Xcode's command line tools.

## First lab check

Use a new private folder and a disposable Android image. You need no second Mac user or Mac root access. Don't connect or eject a disk meanwhile. Stop at the first thing that differs from the tables, also if the script goes on, and keep the folder.

```sh
lab() { caffeinate -is python3 -B Tests/PunchLab/punch_lab.py "$@"; }
use=(--home ~/punch-lab-first --engine build/Engine/avo-vmm-dev --images /path/to/images --adb "$(command -v adb)")

lab soak "${use[@]}" --cycles 1 --churn-mib 64 --keep-mib 32 --cap-gb 5 --hours 0.5
```

| Watch for | In `results.jsonl`, which also comes on the screen |
| --- | --- |
| The script's own adb server knows no device | `adb lists no device` |
| Android has the token of this run | `Android is up and showed the token`, at each start |
| The Mac's counters rise | `gb` is larger at `cycle` than at `baseline is clean`. If it stays at 0, stop. The cap can't work then |
| Both dry runs agree before the first test cycle | `scanned /data` with `result` set to `clean`, then `baseline is clean` |
| Punches succeed and userdata uses fewer blocks | At `cycle`, `punched_bytes` exceeds `punched_before` and `allocated_bytes` is below `allocated_before` |
| Android starts again with its files | `PASSED`. It comes only after a full scan, another start and the sums |
| Nothing is left | No line with `STILL THERE`. `lab cleanup --home ~/punch-lab-first` prints nothing |

If it fails before `baseline is clean`, stop. Without a baseline the lab cannot attribute the failure to a test cycle.

The Linux tests simulate a full volume. The Mac command excludes `full` because a single `F_PREALLOCATE` call on a sparse disk image wrote about 16 GB in December 2026. The write monitor could not stop that call in time.

## The larger plans

| Plan | Full night | Small |
| --- | --- | --- |
| `soak` | `--cycles 100 --cap-gb 80 --hours 5` | `--cycles 25 --churn-mib 256 --keep-mib 512 --cap-gb 15 --hours 1.5` |
| `kill` | `--cycles 50 --cap-gb 45 --hours 3` | `--cycles 15 --keep-mib 512 --cap-gb 15 --hours 1` |
| `clone` | `--cycles 10 --cap-gb 15 --hours 1` | `--cycles 4 --churn-mib 256 --keep-mib 512 --cap-gb 5 --hours 0.5` |

Keep the larger plans on hold. The commands use the same options as the first check, with `--home` left out or another folder. The times are caps. Nobody has measured a cycle yet. The small plan gives up confidence about rare faults. If nothing fails, 100 cycles rule out a fault in more than about 3% of them, and 25 cycles only one in more than about 12%. For kills it is 6% with 50 and 20% with 15.

| Plan | What it does |
| --- | --- |
| `soak` | Writes, deletes and trims, turns Android off, starts it and checks. Again and again |
| `kill` | Kills the engine after 5 to 20 seconds of writing, deleting and trimming. Files whose `sync` had come back must be there |
| `clone` | Clones the data disks with `clonefile`, as an update does, and fails if macOS makes a copy instead. Punches the ones in use, checks the SHA-256 of the clones, goes back to them and checks Android |

After sync and before deletion, the lab records the punch counter and the bytes allocated to `userdata.img` (`st_blocks` times 512). It checks both every 5 seconds for up to 120 seconds. A successful punch can cover an existing hole. Even a drop in file allocation cannot prove how much space the Mac gained. APFS clones and snapshots can still hold those blocks.

`discard_errors`, `discard_rejected`, `punch_errors` and `punch_unsupported` must be zero. `discard_outside` counts ranges on other partitions that the engine deliberately ignores.

## What counts as a clean scan

1. Compare the SHA-256 of each kept file with the sum of the bytes sent.
2. Stop the Android framework, sync and check that Zygote stopped. Remount `/data` read-only. Check that the same F2FS device backs it and that both the mount and the file system report `ro` in `/proc/self/mountinfo`.
3. Check that the block device number matches the mount. Refuse loop devices. Set the guest device read-only with `blockdev --setro`. Run `fsck.f2fs --dry-run` on it, then repeat with `-f`. Before each run and after the second, check the framework, the mount and the device. `blockdev --getro` must return `1`.
4. Leave the device and `/data` read-only and the framework stopped until power off. Boot again, check Android's quick report for a clean unmount and no error, and compare the files again.

Both dry runs must finish with exit status 0. Each must show the known headings, a clean checkpoint and all ten `[Ok..]` results in order. [Android 17's checker](https://android.googlesource.com/platform/external/f2fs-tools/+/d2790e0e582dd55ed2d49579046747f73ea07f64/fsck/fsck.c#552) prints ten progress steps only when there are more than 1,000 nodes. The lab checks the steps against the reported node count.

Both runs must report a read-only mounted device. The device, sector size, metadata and counts must agree. Neither the valid 4 KiB blocks nor the free 2 MiB segments can exceed the volume size. Use `judge_scans(text, historical=True)` only to read earlier loop captures. The live lab rejects those captures.

Only the forced run prints `Info: Force to fix corruption`. Both print `[FSCK] fixing SIT types`. These lines pass only in their observed positions. The earlier quota complaints came from separate runs. Any quota complaint, mismatch, missing result or unfamiliar line fails the scan.

Keep `fsck.log` private. Report which check failed, why and the line number if given. An unfamiliar format needs review against a fresh capture. A rejection alone does not prove damage.

The lab accepts only the two observed checkpoint formats. A fresh guest showed state `43`. A used guest showed `shutdown(1)` and state `47` with a compacted summary.

The lab saves each boot's quick check in `fsck.log`. It requires one checkpoint followed by `Info: No error was reported`. If the log includes the [boot command](https://android.googlesource.com/platform/system/fs/fs_mgr/+/82b935c429852ae74506089ce83c32ccaa2ad57f/fs_mgr.cpp#328), it must appear once before the report and name `/dev/block/mapper/userdata`. A magic mismatch fails even if the backup superblock passes. Only the first boot after a deliberate kill may report `sudden-power-off` instead of `unmount`.

This checks a read-only mount. A freeze leaves a live mount and cannot substitute for the remount. Neither method proves what an offline check of a detached disk would find. The scan cannot tell what Android repaired at boot after a kill. Only the hashes check file contents.

Exit status 0 means passed, 1 failed or over a limit, and 2 refused to start.

## What it writes

Everything is in `~/punch-lab`, or the folder in `--home`. The script makes it with mode 0700 and refuses a folder that others can read.

- `results.jsonl`, `engine.log`, `adb.log` and `fsck.log` stay.
- `disks-<random>` has the images and disks of one run. It goes when the run passes and stays when it fails, for a look.
- `record.jsonl` names each thing outside that folder, and each folder, before the script makes it.

Outside there is only `/tmp/punchlab-<random>` for sockets, the engine, one adb server and the engine's shared memory. All of it goes at the end of a run, also when it fails.

## Limits

| Limit | Default | When it is reached |
| --- | --- | --- |
| `--cap-gb` | 10 | The engine is killed within about a second, in the middle of a cycle. The run fails |
| `--hours` | 1 | The same |
| `--floor-gb`, free space on the Mac | 20 | The same |

The cap counts what the whole Mac writes to all its disks, also other programs. Quit those that write a lot. Each disk has its own counter. **Don't connect or eject a disk or a disk image during a run.** If one goes away or its counter falls, nobody can say how much was written, and the run fails. A disk that comes counts with all it has written since then. macOS counts data only once it reaches the disk, so the script stops up to 1 GB before the cap. A fast disk can still pass the cap by what it writes in that second, and then the run fails too. One last look comes after everything has ended and gone. The verdict and the log both use it. A plan that has to write more than its cap doesn't start.

## What it ends, and what it leaves alone

- **Only processes it started.** The kernel has to say that a process runs our file, and its arguments need the random folder of the run. A command line that only mentions them is not enough. If nobody can say what a process runs, the script doesn't end it. While one is still there, its record, its volume and all folders stay.
- **Only its own Android gets commands.** The engine gives Android a random token before it starts. Until the guest shows it, the script only asks three questions. Each later command checks the token again in the same shell and does nothing without it.
- **Your adb devices stay out of reach.** The script has its own adb server on a socket in its own folder. USB, emulators and network discovery are off. It stops unless that server says that it has no device. It reaches Android through a port that it binds itself, and stops if it can't.
- **Only its own volume is detached.** It asks which device its image has before every try, and names that device and not the folder. Another volume in the same place stays.
- **No folder is removed across a mount.** The script looks at every folder below first, without asking `hdiutil`. If any is on another file system, nothing goes.

While a run lasts, other programs on this Mac can reach the test Android through that port. It has no data of yours and no shared folder.

## After a crash

If the script itself was killed or the Mac restarted, the next start refuses and says what is left.

```sh
python3 -B Tests/PunchLab/punch_lab.py cleanup
```

It removes only what the record names, checks each thing first and says what it couldn't remove. It keeps disks of failed runs. Add `--disks` to delete those too.

### Shared memory

macOS can't list shared memory. The script writes down the names that the engine tells it, and removes those. **Names that the engine never told can stay after an abrupt end.** The engine makes them only for a display that somebody watches. The script never does, so don't connect a window to this engine.

To look, take the number from `engine` in the lines `Android is up and showed the token` of `results.jsonl`. An engine that ended before that has no such line.

```sh
python3 -B Tests/PunchLab/punch_lab.py memory 12345
python3 -B Tests/PunchLab/punch_lab.py memory 12345 --remove
```

The first shows what is there and the second removes it. It tries the names for sound and for the first 16,383 frame layouts of all 16 displays. It refuses if a process has that number now, because the memory can be its own. A restart of the Mac removes all shared memory, also what this can't find.

## What it does not cover

- **Power cuts.** A killed engine leaves its writes with macOS. Only cutting the power shows what reaches the drive.
- **`avo-vmm update` and `--revert`.** `clone` does the same to the disks by hand. The developer engine refuses both commands, and the release engine takes no image with adb.
- **Full disks.** Only the Linux stand-ins simulate running out of space.
- **Volumes that can't punch holes.** The engine's tests use exFAT.
- **How punching feels.** The results have `punch_max_us`, the longest single request. Nobody looks at the screen.

## Test the script

```sh
python3 -B -m unittest discover -s Tests/PunchLab
```

CI runs these tests in a separate Linux job. They need Bash and use one worker per available CPU, up to the number of scenarios.
