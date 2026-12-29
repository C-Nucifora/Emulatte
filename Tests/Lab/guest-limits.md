# Check the guest limits on a real guest

The last run at 6,000 views exhausted a 192 MiB heap twice with 15 windows.
Repeat the timing and memory checks at 2,500 views. Report one window and
15 windows separately.

- [ ] The `mac-folder-loop` thread exists while a shared file is open.
- [ ] A loop cut during a write leaves the Mac's original intact.
- [ ] A normal save arrives whole.
- [ ] Timing with taps and with scrolling, while watching for memory errors.
- [ ] The large non-Latin screen, with the heap written down.
- [ ] The same with 15 windows, and how long a click and a typed letter take there.
- [ ] The heap with as many shared files open as one app may have.
- [ ] A link in a long text and the last row of a long table are in the window's tree.

The owner of the Mac checks the last one by ear too, [with VoiceOver](#listen-with-voiceover).
Nobody else turns VoiceOver on, because it speaks on that Mac.

## Set up

Use a disposable development guest that allows `adb root`, on an image built
from the commit under test. Discard the guest afterwards. Set `SERIAL`,
`RUNTIME` and `SOURCE` as in the [lab install steps](install.md).

`adb root` restarts `adb` in Android and drops the connection, so connect again
after it. Restart Android by stopping and starting it in the Mac app, not with
`adb reboot`, and then connect again too.

Name a new folder inside your own lab folder. Everything these steps make on
the Mac goes there, so you can delete it at the end.

```sh
LAB='/path/to/your/lab/folder/guest-limits'
mkdir "$LAB" && mkdir "$LAB/shared" && cd "$LAB"
```

Fetch the lab APKs that the Android guest workflow built from the same commit.
You can also [build them on Linux](README.md#collect-binaries-on-a-builder).

```sh
COMMIT=$(git -C "$SOURCE" rev-parse HEAD)
RUN=$(cd "$SOURCE" && gh run list --workflow guest.yml \
  --commit "$COMMIT" --status success --limit 1 --json databaseId --jq '.[0].databaseId')
(cd "$SOURCE" && gh run download "$RUN" --name emulatte-lab --dir "$LAB/apks")
(cd "$LAB/apks" && shasum -a 256 -c SHA256SUMS && cat source-commit.txt)
```

## Shared files and their loop

Allow 20 minutes. Use the Mac app and the service in the matching image. The
bundle contains only the traced service for this image. If you need an APK
update, install `EmulatteGuestService-lab.apk` as in the [install steps](install.md)
and leave tracing off until the timing checks. Restart Android and unlock it
before choosing the folder. If the service restarts, choose the folder again.

1. Make a file of 10 MiB. In the Mac app's library, open **Sharing > Shared
   folder**. Click **Choose Folder…**, select `shared` in your lab folder and
   click **Share Folder**. Keep Android unlocked.

   ```sh
   mkfile 10m "$LAB/shared/big.bin"
   ```

2. Restart `adb` as root. This drops the connection. Reconnect before
   continuing and check that `id -u` prints `0`.

   ```sh
   adb -s "$SERIAL" root
   ```

   Find the file from Android. The first query prints the folder's
   `document_id`. Put it in `ROOT`. The second prints the file's. Put that in
   `FILE`.

   ```sh
   adb -s "$SERIAL" shell id -u
   folder_start=$(adb -s "$SERIAL" shell date +%s.%N)
   DOCS=content://org.local.emulatte.guest.macfolder
   adb -s "$SERIAL" shell content query --uri "$DOCS/root"
   ROOT='paste the folder ID'
   adb -s "$SERIAL" shell content query --uri "$DOCS/document/$ROOT/children"
   FILE='paste the file ID'
   ```

3. Hold the file open for 30 seconds, and look at the service's threads and at
   the Mac's open files while it is held and again after it closes.

   ```sh
   look() {
     adb -s "$SERIAL" shell 'ps -T -p $(pidof org.local.emulatte.guest)' | grep -E 'mac-folder-loop|FuseAppLoop'
     lsof -c Emulatte | grep big.bin
   }
   adb -s "$SERIAL" shell "content read --uri '$DOCS/document/$FILE' | sleep 30" &
   sleep 5; echo "held:"; look
   wait; sleep 2; echo "closed:"; look
   ```

4. Save a file normally, then cut the loop in the middle of a second save.
   `content write` empties the file first, as an editor does. Both sums must
   match. After the cut, check that the Mac still has the same contents.

   ```sh
   head -c 5000000 /dev/urandom > "$LAB/new.bin"
   adb -s "$SERIAL" push "$LAB/new.bin" /data/local/tmp/new.bin
   adb -s "$SERIAL" shell "content write --uri '$DOCS/document/$FILE' < /data/local/tmp/new.bin"
   sleep 2
   shasum "$LAB/new.bin" "$LAB/shared/big.bin"
   cat > "$LAB/cut-loop.sh" <<'SH'
   vold=$(pidof vold) || exit 1
   mounts=$(grep -o '/mnt/appfuse/[^ ]*' "/proc/$vold/mounts") || exit 1
   for mount in $mounts; do
     echo "cutting $mount"
     nsenter -t "$vold" -m -- umount -f "$mount" || exit 1
   done
   SH
   adb -s "$SERIAL" push "$LAB/cut-loop.sh" /data/local/tmp/cut-loop.sh
   cat > "$LAB/cut-write.sh" <<'SH'
   (head -c 1048576 /dev/zero; sleep 20) | content write --uri "$1" &
   sleep 10
   sh /data/local/tmp/cut-loop.sh || exit 1
   wait
   SH
   adb -s "$SERIAL" push "$LAB/cut-write.sh" /data/local/tmp/cut-write.sh
   adb -s "$SERIAL" shell sh /data/local/tmp/cut-write.sh "'$DOCS/document/$FILE'"
   sleep 2
   shasum "$LAB/shared/big.bin"
   ls -l "$LAB/shared"; echo "after the cut:"; look
   ```

   Then repeat the first `content write` and its two sums. A save after a cut
   must arrive too.

5. Break the loop with ten files open in each of 14 rounds. The 140 opens
   exceed the allowance for one app on either heap.

   ```sh
   cat > "$LAB/loop-check.sh" <<'SH'
   for round in 1 2 3 4 5 6 7 8 9 10 11 12 13 14; do
     for file in 1 2 3 4 5 6 7 8 9 10; do
       content read --uri "$1" 2>/dev/null | sleep 20 &
     done
     sleep 12
     sh /data/local/tmp/cut-loop.sh || exit 1
     wait
     echo "round $round done"
   done
   content read --uri "$1" | wc -c
   SH
   adb -s "$SERIAL" push "$LAB/loop-check.sh" /data/local/tmp/loop-check.sh
   adb -s "$SERIAL" shell sh /data/local/tmp/loop-check.sh "'$DOCS/document/$FILE'"
   echo "after:"; look
   adb -s "$SERIAL" logcat -d -T "$folder_start" -s EmulatteGuestService:W | grep 'loop thread'
   ```

   Check that the loop thread and the Mac file both disappear after the cut.
   If either survives or `nsenter` fails, the cut is unconfirmed. Repeat on a
   fresh test file before drawing a conclusion about the save. Check for a
   `cutting` line and a completion message in each of the 14 rounds.

| Read | Pass | Fail |
| --- | --- | --- |
| `held:` in step 3 | One `mac-folder-loop` thread, and `big.bin` open on the Mac | `FuseAppLoop` means Android refused the hidden call and the service fell back |
| `closed:` in step 3 | Neither | Either one is still there |
| Both saves in step 4 | The two sums match | The save is lost or cut. Stop and report it |
| Last sum after the cut in step 4 | Same as before the cut | If the cut succeeded, stop and report the changed file |
| `cutting` in step 4 | One line for each mount | None means nothing was cut. Raise `sleep 10` |
| `after the cut:` in step 4 | Neither thread nor file. Only `big.bin` in the folder | The Mac still holds the file |
| Last number in step 5 | `5000000` | `0`, or an error. The lost files still count |
| `after:` in step 5 | Neither | `big.bin` is still open on the Mac |
| Log line in step 5 | None | A line that says Android refused the loop thread |

If `held:` shows neither thread, the file was not held. Repeat step 3 before
reading the rest. If a round in step 5 ends without a mount to cut, raise its
`sleep 12` and its `sleep 20` by the same amount.

## Heap with many shared files

Allow 5 minutes. Leave the folder shared. Android keeps a 128 KiB buffer for
each open file. Check the [heap profile](../../Android/Image/README.md#java-heap-by-guest-memory)
for this guest.

1. Choose **Android > Show Android System** in the Mac app. Start the save
   checks, click **Choose folder**, open **Mac** in the picker's menu and allow
   access to the folder. Wait for `PASS folder`.

   ```sh
   adb -s "$SERIAL" shell am start -n org.local.emulatte.lab/.SaveActivity
   ```

2. Read the heap. Click **7. Open or close too many** and wait for `PASS many`. Read the
   heap again. Click the button once more, wait for `PASS many: closed them`
   and read it a last time.

   ```sh
   adb -s "$SERIAL" shell dumpsys meminfo org.local.emulatte.guest | grep 'Dalvik Heap'
   ```

| Read | Pass | Fail |
| --- | --- | --- |
| `PASS many` | `96 files open` on a 192 MiB heap or `128 files open` on a 256 MiB heap | `FAIL many`, or another number |
| Heap in use, the second number from the end | Grows by about 12,300 KB for 96 files or 16,400 KB for 128 | Much more. Report both numbers |

Record the heap after closing. Android can keep the buffers until the next
garbage collection. A high reading immediately after closing does not prove a
leak. All apps together can use twice as many buffers as one app.

## Read about 2,500 views

Allow 40 minutes. Keep Android System open in the Mac app, and leave VoiceOver
and accessibility sharing off, because Android serves one session at a time.
This check needs the traced guest service, `EmulatteGuestService-lab.apk` in
`$LAB/apks`, which exists only for development images. It logs the following numbers for each read.

| Log word | Meaning |
| --- | --- |
| `freshRead` | Milliseconds to read and encode the screen after Android's cache was cleared |
| `cachedRead` | The same when Android could reuse what had not changed |
| `viewsRead` | Root and child requests, up to 2,500. Check `truncated` in the snapshot |
| `nodesSent` | Elements in the last snapshot |
| `heapKB` | Java heap in use when the reply is ready, in KiB |
| `budgetWait` | Milliseconds from requesting memory to admission for the final attempt, including a cache clear at entry. Nonempty reads only. A retry excludes the discarded attempt's wait, walk and rest. Use `readGap` to see the delay between completed reads |
| `readGap` | Milliseconds between successive nonempty reads finishing on the same display, including unchanged reads |
| `readProfileNs` | Eight optional timings in nanoseconds after `heapKB`. [Profiling](#where-a-read-spends-its-time) is off by default |
| `clickDrain` | Times an older read waiting for memory took enough space to block a queued click that had fit just before it |
| `clickDisplaced` | Same count for older reads that had given up their turn to an action |

The two click counters include zeroes. Each describes one click that got
a turn. Cancelled clicks produce no sample. Neither counter measures the
delay or tells us which read would have won without that reservation.

1. If needed, install the traced service as the [install steps](install.md)
   describe, restart Android and unlock it. Reuse the traced APK if already
   installed. Save the old trace setting before turning the trace on.

   ```sh
   previous=$(adb -s "$SERIAL" shell getprop log.tag.EmulatteLab) || exit 1
   case "$previous" in *[!A-Za-z0-9]*) echo "Unexpected trace tag"; exit 1;; esac
   adb -s "$SERIAL" shell setprop log.tag.EmulatteLab DEBUG
   ```

2. Make a page of tiny buttons. Android offers each one as a view, and all of
   them fit on one screen. An element scrolled out of sight counts as read but
   is not sent, so an ordinary long table would not do.

   ```sh
   page() {
     python3 -B - "$1" "${2:-0}" > "$LAB/views-$1-${2:-0}.html" <<'PY'
   import sys
   rows, characters = map(int, sys.argv[1:])
   print("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'><title>Views</title><style>"
         "body{margin:0;height:110vh}input{display:block;width:100vw;height:10vh;margin:0}"
         "div{display:grid;grid-template-columns:repeat(60,1fr);height:80vh}"
         "button{padding:0;border:0;overflow:hidden;font-size:4px;min-width:0;min-height:0}</style>"
         "<input type=checkbox aria-label=Change><div>")
   print("".join(f"<button>{n}{'語' * characters}</button>" for n in range(rows * 60)), "</div>")
   PY
     adb -s "$SERIAL" push "$LAB/views-$1-${2:-0}.html" /sdcard/Download/
   }
   page 40
   page 25
   page 40 144
   ```

   The last page has 144 Japanese characters in each button, close to the 1 MiB
   of text that one snapshot can carry.

3. In Android, open **Files**, then **Downloads**, then `views-40-0.html` with
   HTML Viewer. Leave it in front on Android System, which is display 0.

4. In a second Terminal window, start one watch and keep it running.

   ```sh
   python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" \
     watch 0 --allow-accessibility > "$LAB/views.jsonl"
   ```

5. Check that the screen is as large as intended. `nodes` should be between
   2,400 and 2,500 and `truncated` false. If it was cut, make a page with fewer
   rows. Wait for the buttons to appear before checking the count. If far fewer
   arrive, the display is too small to show them all.

   ```sh
   python3 -B - "$LAB/views.jsonl" <<'PY'
   import json, sys
   shot = [r for r in map(json.loads, open(sys.argv[1])) if r.get("event") == "snapshot"][-1]
   box = next(n["bounds"] for n in shot["nodes"] if n["role"] == "checkbox")
   print("nodes", len(shot["nodes"]), "truncated", shot["truncated"],
         "tap", (box[0] + box[2]) // 2, (box[1] + box[3]) // 2)
   PY
   ```

   **Replace both numbers below** with the two that it prints after `tap`. The
   ones here are only an example, and a tap in the wrong place changes nothing.

   ```sh
   X=540 Y=300
   ```

6. Measure ten seconds of taps and ten of scrolling. Android reads a scrolling
   window one view at a time, so expect scrolling to be the slowest.

   ```sh
   heap() { adb -s "$SERIAL" shell dumpsys meminfo org.local.emulatte.guest | grep -E 'Dalvik Heap|TOTAL PSS'; }
   read_counts() {
     adb -s "$SERIAL" logcat -b main -d -T "$since" --pid="$service_pid" -v raw -s EmulatteLab:D
   }
   measure() {
     service_pid=$(adb -s "$SERIAL" shell pidof org.local.emulatte.guest) || return 1
     since=$(adb -s "$SERIAL" shell date +%s.%N) || return 1
     start_ns=$(python3 -B -c 'import time; print(time.time_ns())')
     (for second in 1 2 3 4 5 6 7 8 9 10; do heap; sleep 1; done) > "$LAB/heap.txt" &
     adb -s "$SERIAL" shell "timeout 10 sh -c 'while :; do $1; done'"
     read_counts > "$LAB/during.txt" || return 1
     sleep 15
     read_counts > "$LAB/after.txt" || return 1
     test "$service_pid" = "$(adb -s "$SERIAL" shell pidof org.local.emulatte.guest)" || return 1
     python3 -B - "$LAB/views.jsonl" "$start_ns" <<'PY'
   import json, sys
   start = int(sys.argv[2])
   counts = []
   with open(sys.argv[1]) as stream:
       for line in stream:
           if not line.endswith("\n"):
               sys.exit("A frame is still being written. Repeat this check when the page settles.")
           row = json.loads(line)
           if row.get("event") != "snapshot" or row["time_ns"] < start:
               continue
           n = len(row["nodes"])
           counts.append(n)
           if row["truncated"]:
               print("cut seq", row["seq"], "nodes", n)
   if counts:
       print("snapshots", len(counts), "minimum", min(counts), "final", counts[-1])
   else:
       print("No new snapshot. Check the watch and input coordinates, then repeat.")
   PY
     python3 -B - "$LAB/during.txt" "$LAB/after.txt" <<'PY'
   import re, statistics, sys
   def read(path):
       with open(path) as log:
           rows = re.findall(r"(?m)^0 (freshRead|cachedRead|viewsRead|nodesSent|heapKB) (\d+)$", log.read())
       return [(name, int(value)) for name, value in rows]
   during, after = read(sys.argv[1]), read(sys.argv[2])
   if after[:len(during)] != during:
       sys.exit("The trace rotated during measurement. Repeat the run.")
   busy = [value for name, value in during if name in ("freshRead", "cachedRead")]
   rest = sum(max(100, min(took, 1_000)) for took in busy[:-1])
   elapsed = sum(busy[1:]) + rest
   if len(busy) < 2:
       print("Too few completed reads to check the rest rule. Repeat the measurement.")
   else:
       print(f"{len(busy)} reads, at least {elapsed} ms between first and last, {rest} ms of rest,",
             "rest rule holds" if elapsed <= 10_500 else "REST RULE BROKEN, expected at most 10500 ms")
   for kind in ("freshRead", "cachedRead", "viewsRead", "nodesSent", "heapKB"):
       values = [value for name, value in after if name == kind]
       print(kind, f"{len(values)} minimum {min(values)} median {statistics.median(values):g} largest {max(values)}" if values else "none")
   PY
     wait
     echo "heap: size, in use and free are the last three numbers, in KB"
     sort "$LAB/heap.txt" | uniq
   }
   echo "tapping";   measure "input tap $X $Y; sleep 0.1"
   echo "scrolling"; measure "input swipe $X 900 $X 800 80; input swipe $X 800 $X 900 80"
   adb -s "$SERIAL" logcat -d | grep -E 'OutOfMemoryError|Process org.local.emulatte.guest .*died'
   ```

   For each tap and scroll run, record the minimum node count, the final
   count and every `cut seq` line. The check reads every snapshot from the
   start of input through the settling period. Compare the minimum with
   `nodesSent` in the trace. The trace includes unchanged reads too.

   Count from the first completion to the last in log order. The first read may
   have started before the taps. Count its rest, but leave out its duration.
   The last read can rest after the measurement. Between reads the guest waits
   the previous read time, with a 100 ms floor and a 1,000 ms ceiling. Allow
   500 ms for the commands around the ten seconds of input. This lower bound
   can catch a missing rest but cannot prove that every interval was long enough.

7. Open `views-40-144.html` and repeat steps 5 and 6. Write down the larger of the
   `heapKB` readings and the heap in use from `heap.txt`. This command prints
   the heap limit, 192 or 256 MiB.

   ```sh
   adb -s "$SERIAL" shell getprop dalvik.vm.heapgrowthlimit
   ```

8. Open `views-25-0.html` and repeat steps 5 and 6. Expect 1,500 to 1,600 nodes
   for this page. It has 1,500 buttons, the old limit, and shows how the time grows.

Take the largest median read for 40 rows, over both pages, fresh and cached,
tapping and scrolling. Call it T.

| Result | What to do |
| --- | --- |
| Any `cut seq` line or a minimum below the expected range | Report the page, input, sequence and count even if the final page is complete. Repeat before relying on the timings |
| Complete pages and T at most 650 ms | Keep 2,500 |
| T is more than 650 ms | Report T and the new estimate, 2,500 × 650 ÷ T rounded down to 500, with a floor of 1,500 |
| A memory error, or the service died | Stop and report the error and the largest heap sample |
| More than three quarters of that heap in use, 147,456 or 196,608 KB | Report it before the limit lands. Shared files need another eighth |
| `REST RULE BROKEN` | A read did not earn its rest. Report it as a bug |

A change can wait for the end of one read and an equal rest before the read
that finds it. So VoiceOver can be three reads late. 650 ms keeps that under
two seconds. That bound is our choice, not Android's.

### Where a read spends its time

To profile a page, keep the debug trace from step 1 on and stop the watch.
Save the first run's files before repeating it. Only the value `on` enables
the profile. Each watch reads this setting when it opens.

```sh
profile=$(adb -s "$SERIAL" shell getprop log.tag.EmulatteLabProfile) || exit 1
case "$profile" in *[!A-Za-z0-9]*) echo "Unexpected profile tag"; exit 1;; esac
adb -s "$SERIAL" shell setprop log.tag.EmulatteLabProfile on
```

Repeat steps 4 to 6 on the same page. Stop the watch and restore the setting
in the same terminal before starting another watch.

```sh
adb -s "$SERIAL" shell setprop log.tag.EmulatteLabProfile "${profile:-''}"
```

In the raw log in `after.txt`, group records by display. Each `freshRead` or
`cachedRead` starts a group. The profile follows `heapKB` even for unchanged
and empty screens. Attempts discarded before the reply is ready have no profile.

```text
display readProfileNs root child hint parcel tree json entryClear readClear
```

| Column | What the watch timed |
| --- | --- |
| `root`, `child` | Android's `getRoot` and `getChild` calls, including cache hits, waits and missing results |
| `hint` | Traversal and label lookups, including calls that return nothing |
| `parcel` | Obtaining a parcel, copying a returned view into it and reading its size. Includes views from hint lookups. Excludes charging the budget and recycling the parcel |
| `tree` | Building the snapshot, including masking, ordering, action targets and references |
| `json` | Encoding the snapshot, including trimming and any second pass. Excludes the reply digest |
| `entryClear` | Android's `clearCache` calls during admission. These also count in `budgetWait` for nonempty reads |
| `readClear` | The same calls after admission. A clear during encoding also counts in `json` |

Divide by 1,000,000 for milliseconds. Keep Android awake because the profile
clock includes sleep and the read timers use uptime. A timed-out app can give
a zero read duration even when its fetch took seconds.

The columns overlap and omit window discovery, copying view fields, most
accounting, permission checks and delivery. Clear times exclude waiting for
the cache lock and clears by other watches. To check the cost of profiling,
compare `freshRead`, `cachedRead` and `readGap` at matching node counts.
The profile samples the clock twice per lookup, parcel, tree, encode and clear.
Its one extra log line shares the access check for `heapKB`.

## Measure 15 windows, clicks and typing

Allow 15 minutes. The last section fills one window with web content. This one opens
the lab app's own screen of 2,400 text views, each with 144 Japanese characters. A line on
it changes ten times a second for two seconds of every three, so Android's cache is
cleared now and then. It measures one window first, then 15 at once. It also opens the
link in a long text.

This needs the traced guest service from the last section too.

Close all app windows in the Mac app and stop the watch from the last section. Leave
VoiceOver off. The runner makes its own 15 panels and removes them.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases limits --allow-accessibility | tee "$LAB/limits.jsonl"
adb -s "$SERIAL" logcat -d | grep -E 'OutOfMemoryError|Process org.local.emulatte.guest .*died'
```

There are two `limits` rows, one for each number of windows. The runner
streams numeric counters from the guest service between two unique log
markers for each run. It leaves log contents and buffer sizes alone.
Repeat the run if the reader loses a marker or the service restarts.

| Field | What it says |
| --- | --- |
| `windows`, `nodes`, `cut` | Windows, final elements in each and how many final snapshots were cut |
| `snapshots`, `startup_empty`, `min_nodes` | Per window, all received snapshots, initial empty frames and minimum size after those frames. A later empty frame counts as zero |
| `cuts` | Display, sequence and size of every truncated frame, even during startup |
| `active` | The display receiving clicks and keys, with its own `budgetWait` and `readGap`. The same fields outside `active` cover all displays |
| `cachedRead`, `freshRead` | Milliseconds for one read, with and without Android's cache, over all windows |
| `readProfileNs` | With [profiling](#where-a-read-spends-its-time) enabled, one entry per sampled display. Each gives the display ID, sample count and the median and largest time in nanoseconds for each of the eight phases. Both `limits` and `mac-commit` omit this field when no complete samples arrive. |
| `click_ms` | From a click on the Mac until a snapshot shows the next count |
| `focus_ms` | From requesting focus on an unfocused field until a new snapshot shows focus on that field with its value unchanged |
| `already_focused` | Number of requests where the field already had focus. These contribute no timing sample |
| `typing_ms` | From starting `adb` input until a snapshot shows the expected text in the field |
| `heap_kb` | Largest sample from the trace at each read and `dumpsys meminfo` after each letter. A peak between samples can still escape |

| Result | What to do |
| --- | --- |
| `long-link-opened` is there | Pass. The link near the start of a long text works |
| `cuts` is empty and each of `min_nodes` is above 2,400 | Pass. Otherwise report the minima, cuts and final sizes. A complete last screen can hide a short one |
| `click_ms` or `typing_ms` has a median above 2,000 with one window | Report it. A click can wait for three reads |
| Larger `click_ms`, `focus_ms` or `typing_ms` with 15 windows | Write them down. They include the time that this one Python program takes to parse 15 streams, so they overstate the guest's delay. `cachedRead` and `freshRead` are the guest's own times |
| `heap_kb` above three quarters of the heap, 147,456 or 196,608 | Report it before the limit lands |
| A memory error, or the service died | Stop and report it |

Report the median and largest `active.budgetWait` and `active.readGap` for both runs.
The gap includes writing, resting, waiting for changes, admission and reading.
The wait excludes rest and the read itself. Subtracting medians cannot isolate
the other costs. A read already queued when a click arrives can delay its result.

`limits` and `mac-commit` run ten trials with one window and ten with 15.
Each `_ms` field reports the sample count, median and largest time. The runner
asks Android to select the window after every click, even when the field
already has focus. The guest can skip identical snapshots. If the field
already had focus in all ten trials, `focus_ms` is null. Otherwise the
sample count plus `already_focused` must equal ten. The runner ignores
snapshots decoded before the request when timing a change of focus.
Timing for the letter starts after the focus check.

If `heapKB` is null, check the traced APK and trace setting. If `cachedRead` or
`freshRead` is null, no such read happened. Run it again. A cached read can
still miss Android's cache if another window clears it.

### Time Mac text commits

Run this optional case separately with the same setup.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases mac-commit --allow-accessibility | tee "$LAB/mac-commit.jsonl"
```

Compare `click_ms` and `focus_ms` with `limits` at one and 15 windows. Check
the same counts, cuts and heap samples. For `mac-commit` the focus snapshot
must be complete. The runner then checks the lab editor through `text.attach`.

Two timers start when the runner sends the letter. `commit_ms` ends when a
new, complete accessibility snapshot shows the expected text in the same
focused field. `applied_ms` ends when the runner receives the matching
`applied` reply. Either can arrive first. A late reply adds no time to
`commit_ms`. Android can acknowledge a letter it dropped, so the runner
requires both observations and rejects a change of editor. Neither timer
includes attachment, Mac keyboard handling or screen rendering.

Every display must report a higher animation counter during each half of the
run. A frozen window fails the case even if the guest keeps reading it.
`nodesSent` counts snapshots prepared before the guest suppresses duplicates
and writes to the socket. Compare it with the received `snapshots` counts.

### Type ten letters without refocusing

Use the developer engine's named socket and a guest with `window-port`.
Run both routes on the same build with all app windows closed.

```sh
for route in window manager; do
  python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
    cases mac-commit --burst "$route" --allow-accessibility | tee "$LAB/burst-$route.jsonl"
done
```

Each run opens one panel, then 15. The manager grants accessibility on
5701. For `window`, the runner sends each panel's port byte on 5702 for
watches, actions and typing. For `manager`, it uses 5701 throughout.

At each window count the runner clicks and focuses once, then sends ten
distinct letters on one `text.attach` connection, aiming for 100 ms between
sends. Compare `send_gap_ms`, `first_applied_ms` and `subsequent_applied_ms`
by `listener` and `windows`. Replies can arrive during typing. Android can
acknowledge dropped letters. `final_snapshot_ms` runs from the last send
to the first complete accessibility snapshot with the exact text in the
same focused field. None of these times measure screen rendering.

### Time a typing change at the engine

Use a disposable headless guest with the lab APK and the default 720 by
1280 app panels. Close all other app windows. Add `--frame-times` to
either burst run to time a marker drawn by the lab text field.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases mac-commit --burst window --frame-times --allow-accessibility | tee "$LAB/typing-frames.jsonl"
```

Only the typing panel draws the marker. It contains a fresh session
number and the length of the matching prefix of the ten test letters.
The runner samples 40 pixels per frame at known positions. It checks
the empty marker before sending, matches each event to its frame slot
and requires the complete marker at the end. It saves no frames or
editor contents. The normal lab field and the shipping app never draw
the marker.

`frameTimes.prefix_ms` measures each send to the first observed engine
event with that exact prefix. A null means that prefix was never observed.
`final_ms` starts at the tenth send. `change_gap_ms` measures the intervals
between observed nonempty prefixes. Check `skipped`, `sequence_gaps` and
`overtaken` for missed prefixes, gaps in the event stream and slots no
longer safe to read. Android can draw several edits together.

These times include the lab marker and the extra reader. They end on
the Mac at the engine connection, before the app presents the frame.
They exclude physical keyboard input and display refresh. Compare with
an unmarked burst to check for measurement overhead.

### Compare a flat tree with nested views

The default fixture puts 2,400 text views under one parent. To measure
how the tree shape affects Android's prefetch, run the same case again
with the text views in 50 groups of 48, then with nested and flat siblings.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases mac-commit --allow-accessibility --grouped-views | tee "$LAB/mac-commit-grouped.jsonl"
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases mac-commit --allow-accessibility --mixed-views | tee "$LAB/mac-commit-mixed.jsonl"
```

All three runs use the same text, view IDs, order, positions, button and editor.
The guest reads the extra layout nodes and leaves them out of the snapshot.
The mixed tree starts with 48 leaves and has 24 sections. Each section
has a layout with 49 leaves followed by 49 siblings. This tests what
happens when fetching the first branch can fill a whole prefetch batch.
Expect 2,405 reads for a complete flat tree, 2,455 for grouped and 2,453
for mixed. Before reporting `groupedViews` or `mixedViews`, the runner
checks the count on every display to catch an older APK that ignored the option.

After startup, check for 2,404 nodes per snapshot in all three runs, no cuts
and animation progress on every display. Compare child lookup time in
`readProfileNs` alongside the click, focus and text times. A result on a
grouped tree only tells us about apps with that structure.

To test sibling prefetch on a row, add `--nested-views` to `cases mac-commit`.
Each of 50 groups starts with two text views followed by ten rows of three.
The guest reads the 550 layouts but omits them from the snapshot. Before
reporting `nestedViews`, the runner checks for 2,155 `viewsRead` and 1,604
`nodesSent` on each display. Check for cuts after startup and compare timings
separately because this run has 1,600 text views.

### Focus and text on 28 December 2026

On an M3 Pro, four fresh Android 17 guests ran the same `mac-commit` case.
Each had four virtual CPUs, 4 GiB of memory and a 192 MiB heap growth limit.
Each ran ten trials with one 720 × 1280 window, then ten with 15 windows.
The first and last guests used `f1e4b986`, which gives a fresh focus request
priority. The middle two used `fc46485e`. Each row gives the median of 20
observations in milliseconds.

| Windows | Guest | Click seen | Focus seen | Text seen | Applied reply | Click, focus and text combined |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Before | 559 | 1,013.5 | 587 | 13.5 | 2,188.5 |
| 1 | After | 567.5 | 625 | 587 | 10.5 | 1,793 |
| 15 | Before | 2,536.5 | 7,874.5 | 2,676 | 17.5 | 12,156 |
| 15 | After | 2,890 | 3,298 | 3,294 | 26 | 10,433.5 |

The last column adds the three observation times within each trial before
taking the median. It excludes setup, attachment and the overlapping reply.
Focus appeared sooner at both window counts. With 15 windows, clicks and
text took longer to appear. These timings include reading the accessibility
trees. They cannot tell us when a physical key press would appear on screen.

After the initial blank reports, every snapshot contained all 2,404 nodes.
The animation counter on every display advanced in both halves of each run.
The independent traces agreed, with no interrupted reads or service restarts.

## Read the window's tree

Allow 15 minutes. This needs no VoiceOver. The Mac app fetches Android's screen only while
VoiceOver or Switch Control is on, so its own window shows nothing here. Instead, a small
test window shows what the guest sent, with the Mac app's own accessibility code, and a
second program reads it as VoiceOver would.

The first time, macOS asks to allow your terminal under **System Settings > Privacy &
Security > Accessibility**. Ask the owner of the Mac to allow it. Without it the reader stops
and says so.

1. Open the lab app's long text, one Android text view of 9,022 characters with a link near
   the start. Keep watching until the expected text appears. The first snapshot
   can arrive before Android has loaded the page. In a second terminal, run
   `tail -f "$LAB/long-text.jsonl"`. Once you see `Terms` and `links` in the
   same snapshot, stop the watch with Control-C, then run the reader.

   ```sh
   capture() {
     python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" \
       watch 0 --allow-accessibility > "$LAB/$1.jsonl"
   }
   look_at() {
     python3 -B "$SOURCE/Tests/Lab/window_tree.py" "$LAB/$1.jsonl"
   }
   adb -s "$SERIAL" shell am start -W -n org.local.emulatte.lab/.LabActivity --es case long-text
   capture long-text
   ```

   ```sh
   look_at long-text
   ```

2. Make a table of 1,200 rows. Each row and its cell use two views. That leaves
   100 of the 2,500 requests for the window and page. The rows sit forty across
   so they all fit on screen. Run this first.

   ```sh
   python3 -B - > "$LAB/table.html" <<'PY'
   print("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
         "<title>Table</title><style>body{margin:0}div[role=table]{display:grid;height:85vh;"
         "grid-template-columns:repeat(40,minmax(0,1fr));font-size:4px;overflow:hidden}"
         "div[role=row]{min-width:0;white-space:nowrap;overflow:hidden}</style>"
         "<div role=table aria-label=Rows aria-rowcount=1200 aria-colcount=1>")
   print("".join(f"<div role=row aria-rowindex={n}><span role=cell aria-colindex=1>Value {n}</span></div>"
                 for n in range(1, 1_201)), "</div>")
   PY
   adb -s "$SERIAL" push "$LAB/table.html" /sdcard/Download/
   ```

3. In Android, open **Files**, then **Downloads**, then `table.html` with HTML Viewer.
   Leave it in front on Android System. Start the watch and follow
   `"$LAB/table.jsonl"` as above. Stop the watch once a snapshot has
   `Value 1200`. If a settled snapshot is truncated, report its node count and
   last cell. Do not wait for missing rows on a cut page.

   ```sh
   capture table
   ```

   ```sh
   look_at table
   ```

| Read | Pass | Fail |
| --- | --- | --- |
| Long text | `link: "Terms" in a text of 9022 characters` | No `link:` line, other words or a shorter text |
| Table | `table: 1200 rows, the last one has ["Value 1200"]` | Fewer rows, no rows or another last cell |

Check 1,600 row positions separately on the Mac. This test supplies the rows
and cells directly to the window and checks every row, including a spanning
cell. It needs no guest or VoiceOver.

```sh
(cd "$SOURCE" && swift test --filter aLongTableKeepsEveryRowAndItsCells)
```

## Listen with VoiceOver

**Only the owner of the Mac does this**, because it speaks. Allow 10 minutes. In the Mac
app, turn on accessibility sharing and VoiceOver, and approve it for this disposable guest.

1. Open the long text as above. Move VoiceOver to it. Find **Terms** with the Links rotor or
   as the next item, then press it. The text must change to **Opened terms**. Write down how
   you reached it.
2. Open `table.html` as above. Move VoiceOver into the table and to its last cell,
   **Value 1200**. Move up and down with VO-Up Arrow and VO-Down Arrow. It must go from row
   to row there, as it does at the top of the table.

## Clean up

If you enabled the trace, restore its previous setting in the same terminal.

```sh
adb -s "$SERIAL" shell setprop log.tag.EmulatteLab "${previous:-''}"
```

Stop sharing the folder in the Mac app and discard the guest. Then delete
the folder that you named in `LAB`.
