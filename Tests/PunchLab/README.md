# Hole punching on a real Mac

[punch_lab.py](punch_lab.py) starts Android with `--return-free-space`, makes it write and delete, and checks that nothing else changed. It gathers what is missing before that flag can be on by default. **It has not run on a Mac yet.** Its [tests](test_punch_lab.py) use stand-ins on Linux. They cover what the script does when something goes wrong, not hole punching.

It works in a private folder in your own account. It needs no second Mac user and no root.

## What you need

- An Apple Silicon Mac with an APFS disk. By default a run stops when less than 20 GB are free, and `full` starts only with 44 GB free.
- `avo-vmm-dev`, built from a patch series that has `disk.punch_max_us` in `stats`. The script stops if the counter is missing.
- An image from [remix.py](../../Android/Image/remix/README.md). It is a `userdebug` build, and the checks need `adb root`. Never put personal data in this Android.
- `adb` from platform-tools that know `--one-device`.
- Python 3.9 or later, as in Xcode's command line tools.

## Probe a full volume in memory

Before `full` can be written again, it has to be known what a full APFS volume does. [ram_probe.py](ram_probe.py) asks that alone, on a RAM disk of 250 MB, without Android, an engine or `adb`. **It has not run on a Mac.** Its [tests](test_ram_probe.py) use stand-ins on Linux and say nothing about APFS.

```sh
python3 -B Tests/PunchLab/ram_probe.py
```

It does this twice, the second time after killing the writers.

1. Writes 4 MiB at a time, each synced before the next, then smaller pieces down to 4 KiB, until the volume has no room.
2. Tries to write one 4 KiB block 20 times. Each try has to be refused.
3. Deletes the filler. Within 60 seconds the block has to go through, tried every 100 ms.

It prints what it filled, whether the write or the sync was refused, what the volume still called free, and how long the room took to come back. **It can't show** what a disk image costs the SSD, how long that takes on a real drive, or how much room `F_PREALLOCATE` needs.

### What can reach the SSD

Nothing that is written to the volume has a place on the SSD, and the script makes no file elsewhere. What it prints goes to the terminal, 64 KB at most. macOS may log the new disk. That leaves swap, because a RAM disk is ordinary memory that macOS can swap out.

| Guard | Number | What it means |
| --- | --- | --- |
| Free memory to start | 1,024 MiB | Only `Pages free` of `vm_stat`. Inactive and speculative memory doesn't count, because macOS may have to write some of it before it can give it away |
| Memory pressure to start | Normal, level 1 | What `kern.memorystatus_vm_pressure_level` says |
| Free memory while it runs | 512 MiB | Counted the same way |
| Growth of used swap | 32 MB | It stops. This counts all programs |
| All writes that it allows itself | 520 MB | Two fills and the refused tries. Each is counted before it is made, in full, whatever comes of it |
| What the whole Mac writes meanwhile | 200 MB | A second check. It counts all programs, so quit those that write a lot |
| Time | 5 minutes | Each request 20 seconds, each command 20, each try to detach 30 |

**It looks at all of these before each write, and four times a second while it waits for one.** So between two looks it adds at most 4 MiB to memory itself. How much macOS then swaps out before the next look is up to macOS, and nothing here can bound that. The most that could ever go to swap because of the probe is what it puts into memory: 520 MB if all of both fills went there, and about 60 MB for its own processes. With 1 GiB free before the start, none of it should.

### If something goes wrong

- **A keeper process owns the disk.** It detaches it as soon as the probe is gone, also after `kill -9`, first normally and then by force.
- **A watcher process** ends the writers with the probe. If the probe shows no sign of life for 45 seconds, it ends the probe too.
- The probe stops if either of them is gone.
- It writes only to a volume that it has just made on its own RAM disk, through the open folder of that volume.
- If the disk can't be detached, it says `STILL THERE`. The memory stays taken until `ram_probe.py cleanup` or a restart. If somebody kills the probe and the keeper together, `cleanup` is needed as well. It only detaches RAM disks with a volume called `RAMPROBE`.

## Start with these two runs

**Run nothing larger before both have passed.** Use a new private folder and a disposable Android image. Don't connect or eject a disk meanwhile. Stop at the first thing that differs from the tables, also if the script goes on, and keep the folder.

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
| The method works without any punch | `baseline is clean` |
| Punches happen and none fails | At `cycle`, `punched_bytes` is above 0, and `punch_errors` and `punch_unsupported` are 0 |
| Android starts again with its files | `PASSED`. It comes only after another start, the sums and the check that Android makes as it boots |
| Nothing is left | No line with `STILL THERE`. `lab cleanup --home ~/punch-lab-first` prints nothing |

If it fails before `baseline is clean`, the method is at fault and not the punching.

**Don't run `full` for now.** It takes room on its volume with `F_PREALLOCATE`. On 26 December 2026 one such call wrote about 16 GB to the Mac's disk, because the volume is a disk image. The plan gets another way to fill its volume first.

The second run needs at least 44 GB free. It uses the default volume of 24 GB.

```sh
lab full "${use[@]}" --cycles 1 --churn-mib 64 --keep-mib 32 --cap-gb 8 --hours 1
```

| Watch for | In `results.jsonl` |
| --- | --- |
| The volume is the one of this run | `the volume is ours`, with an `image` in `~/punch-lab-first/disks-<random>`. `hdiutil info` shows the same path |
| The room is really gone | `took the room` with `left_mib` at about 200, twice |
| The engine says that the disk is full, and that it has room again | `disk full on` twice. `disk full off` once, because the second time the engine is killed |
| Android recovers both times | Two lines `full`, with `end` as `free space` and `force quit`, then `PASSED` |
| The volume is gone | No line with `STILL THERE`. `hdiutil info` no longer shows the image |

## The larger plans

| Plan | Full night | Small |
| --- | --- | --- |
| `soak` | `--cycles 100 --cap-gb 80 --hours 5` | `--cycles 25 --churn-mib 256 --keep-mib 512 --cap-gb 15 --hours 1.5` |
| `kill` | `--cycles 50 --cap-gb 45 --hours 3` | `--cycles 15 --keep-mib 512 --cap-gb 15 --hours 1` |
| `clone` | `--cycles 10 --cap-gb 15 --hours 1` | `--cycles 4 --churn-mib 256 --keep-mib 512 --cap-gb 5 --hours 0.5` |
| `full` | `--cycles 2 --cap-gb 15 --hours 1` | `--cycles 1 --churn-mib 256 --keep-mib 512 --cap-gb 8 --hours 0.5` |
| All four together | At most 155 GB and 10 hours. About 100 GB expected | At most 43 GB and 3.5 hours. About 22 GB expected |

Run them like the two above, with `--home` left out or another folder. The times are caps. Nobody has measured a cycle yet. The small plan gives up confidence about rare faults. If nothing fails, 100 cycles rule out a fault in more than about 3% of them, and 25 cycles only one in more than about 12%. For kills it is 6% with 50 and 20% with 15.

| Plan | What it does |
| --- | --- |
| `soak` | Writes, deletes and trims, turns Android off, starts it and checks. Again and again |
| `kill` | Kills the engine after 5 to 20 seconds of writing, deleting and trimming. Files whose `sync` had come back must be there |
| `clone` | Clones the data disks with `clonefile`, as an update does, and fails if macOS makes a copy instead. Punches the ones in use, checks the SHA-256 of the clones, goes back to them and checks Android |
| `full` | Fills its own small volume while Android writes. Once it frees the space, once it kills the engine first |

Android sends discards up to a minute after a delete, without being asked. So the punch check looks every 5 seconds for up to 120 seconds, until more is punched than before the step, and records the seconds and the counters each time. Punch errors fail at once.

Each verification compares SHA-256 sums before and after a clean shutdown and cold boot. It requires an unmount checkpoint and Android's "No error was reported" message. Android can skip a full F2FS scan. A pass establishes that the tracked files survived and the boot check accepted the checkpoint. It cannot rule out damage elsewhere or repairs during an earlier recovery boot.

Exit status 0 means passed, 1 failed or over a limit, and 2 refused to start.

## What it writes

Everything is in `~/punch-lab`, or the folder in `--home`. The script makes it with mode 0700 and refuses a folder that others can read.

- `results.jsonl`, `engine.log`, `adb.log` and `fsck.log` stay.
- `disks-<random>` has the images and disks of one run. It goes when the run passes and stays when it fails, for a look.
- `record.jsonl` names each thing outside that folder, and each folder, before the script makes it.

Outside there is only `/tmp/punchlab-<random>` for sockets, the mounted volume of `full`, the engine, one adb server and the engine's shared memory. All of it goes at the end of a run, also when it fails.

## Limits

| Limit | Default | When it is reached |
| --- | --- | --- |
| `--cap-gb` | 10 | The engine is killed within about a second, in the middle of a cycle. The run fails |
| `--hours` | 1 | The same |
| `--floor-gb`, free space on the Mac | 20 | The same |
| `--image-gb`, the size of the volume for `full` | 24 | The volume is full. It can't grow |

The cap counts what the whole Mac writes to all its disks, also other programs. Quit those that write a lot. Each disk has its own counter. **Don't connect or eject a disk or a disk image during a run.** If one goes away or its counter falls, nobody can say how much was written, and the run fails. A disk that comes counts with all it has written since then. The volume of `full` doesn't count, because its data also goes to the disk below it. macOS counts data only once it reaches the disk, so the script stops up to 1 GB before the cap. A fast disk can still pass the cap by what it writes in that second, and then the run fails too. One last look comes after everything has ended and gone. The verdict and the log both use it. A plan that has to write more than its cap doesn't start.

## What it ends, and what it leaves alone

- **Only processes it started.** The kernel has to say that a process runs our file, and its arguments need the random folder of the run. A command line that only mentions them is not enough. If nobody can say what a process runs, the script doesn't end it. While one is still there, its record, its volume and all folders stay.
- **Only its own Android gets commands.** The engine gives Android a random token before it starts. Until the guest shows it, the script only asks three questions. Each later command checks the token again in the same shell and does nothing without it.
- **Your adb devices stay out of reach.** The script has its own adb server on a socket in its own folder. USB, emulators and network discovery are off. It stops unless that server says that it has no device. It reaches Android through a port that it binds itself, and stops if it can't.
- **Only its own volume is detached.** It asks which device its image has before every try, and names that device and not the folder. Another volume in the same place stays.
- **No folder is removed across a mount.** The script looks at every folder below first, without asking `hdiutil`. If any is on another file system, nothing goes.
- **The filler can't land on the Mac's disk.** `full` checks a marker on its volume before each start and each fill. It makes the filler through the open folder of the volume, not through its path. The script checks that the room is gone. The filler does write to the Mac's disk, see [above](#start-with-these-two-runs).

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
- **The Mac's own disk running full.** `full` uses a small volume of its own.
- **Volumes that can't punch holes.** The engine's tests use exFAT.
- **How punching feels.** The results have `punch_max_us`, the longest single request. Nobody looks at the screen.

## Test the script

```sh
python3 -B -m unittest discover -s Tests/PunchLab
```

This needs Linux, Bash and no Mac. CI runs it.
