# Check the guest limits on a real guest

Checks that no host test can make. **None has been run yet.** The steps come from
the Android 17 sources. These must not be skipped:

- [ ] The `mac-folder-loop` thread exists while a shared file is open.
- [ ] A loop cut during a write leaves the Mac's original intact.
- [ ] A normal save arrives whole.
- [ ] Timing with taps and with scrolling, while watching for memory errors.
- [ ] The large non-Latin screen, with the heap written down.
- [ ] VoiceOver reaches a link in a long text and every row of a long table.

## Set up

Use a disposable development guest that allows `adb root`, on an image built
from the commit under test. Discard the guest afterwards. Set `SERIAL`,
`RUNTIME` and `SOURCE` as in the [lab install steps](install.md).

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
RUN=$(gh run list --repo C-Nucifora/Emulatte --workflow guest.yml \
  --commit "$COMMIT" --status success --limit 1 --json databaseId --jq '.[0].databaseId')
gh run download "$RUN" --repo C-Nucifora/Emulatte --name emulatte-lab --dir "$LAB/apks"
(cd "$LAB/apks" && shasum -a 256 -c SHA256SUMS && cat source-commit.txt)
```

## Shared files and their loop

Allow 20 minutes. This check needs the Mac app and the normal guest service.

1. Make a file of 10 MB. In the Mac app's library, open **Sharing > Shared
   folder**. Click **Choose Folder…**, select `shared` in your lab folder and
   click **Share Folder**. Keep Android unlocked.

   ```sh
   mkfile 10m "$LAB/shared/big.bin"
   ```

2. Find the file from Android. The first query prints the folder's
   `document_id`. Put it in `ROOT`. The second prints the file's. Put that in
   `FILE`.

   ```sh
   adb -s "$SERIAL" root && adb -s "$SERIAL" wait-for-device
   adb -s "$SERIAL" logcat -c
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
   `content write` empties the file first, as an editor does. The first pair of
   sums must match. The last sum must be the same again, because the half
   written file must not replace the saved one.

   ```sh
   head -c 5000000 /dev/urandom > "$LAB/new.bin"
   adb -s "$SERIAL" push "$LAB/new.bin" /data/local/tmp/new.bin
   adb -s "$SERIAL" shell "content write --uri '$DOCS/document/$FILE' < /data/local/tmp/new.bin"
   sleep 2
   shasum "$LAB/new.bin" "$LAB/shared/big.bin"
   cat > "$LAB/cut-write.sh" <<'SH'
   (head -c 1048576 /dev/zero; sleep 20) | content write --uri "$1" &
   sleep 10
   vold=$(pidof vold)
   for mount in $(grep -o '/mnt/appfuse/[^ ]*' /proc/$vold/mounts); do
     echo "cutting $mount"
     nsenter -t $vold -m umount -f $mount
   done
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

5. Break the loop with files open, ten files at a time, 100 in all. That is
   more than the 96 that one app may have open.

   ```sh
   cat > "$LAB/loop-check.sh" <<'SH'
   vold=$(pidof vold)
   for round in 1 2 3 4 5 6 7 8 9 10; do
     for file in 1 2 3 4 5 6 7 8 9 10; do
       content read --uri "$1" 2>/dev/null | sleep 20 &
     done
     sleep 12
     for mount in $(grep -o '/mnt/appfuse/[^ ]*' /proc/$vold/mounts); do
       nsenter -t $vold -m umount -f $mount
     done
     wait
     echo "round $round done"
   done
   content read --uri "$1" | wc -c
   SH
   adb -s "$SERIAL" push "$LAB/loop-check.sh" /data/local/tmp/loop-check.sh
   adb -s "$SERIAL" shell sh /data/local/tmp/loop-check.sh "'$DOCS/document/$FILE'"
   echo "after:"; look
   adb -s "$SERIAL" logcat -d -s EmulatteGuestService:W | grep 'loop thread'
   ```

   `umount` can report that the mount is busy. It has still cut the connection.

| Read | Pass | Fail |
| --- | --- | --- |
| `held:` in step 3 | One `mac-folder-loop` thread, and `big.bin` open on the Mac | `FuseAppLoop` means Android refused the hidden call and the service fell back |
| `closed:` in step 3 | Neither | Either one is still there |
| Both saves in step 4 | The two sums match | The save is lost or cut. Stop and report it |
| Last sum after the cut in step 4 | Same as before the cut | **A Mac file was damaged. Stop and report it** |
| `cutting` in step 4 | One line for each mount | None means nothing was cut. Raise `sleep 10` |
| `after the cut:` in step 4 | Neither thread nor file. Only `big.bin` in the folder | The Mac still holds the file |
| Last number in step 5 | `5000000` | `0`, or an error. The lost files still count |
| `after:` in step 5 | Neither | `big.bin` is still open on the Mac |
| Log line in step 5 | None | A line that says Android refused the loop thread |

If `held:` shows neither thread, the file was not held. Repeat step 3 before
reading the rest. If a round in step 5 ends without a mount to cut, raise its
`sleep 12` and its `sleep 20` by the same amount.

## Read about 6,000 views

Allow 40 minutes. Keep Android System open in the Mac app, and leave VoiceOver
and accessibility sharing off, because Android serves one session at a time.
This check needs the traced guest service, `EmulatteGuestService-lab.apk` in
`$LAB/apks`, which exists only for development images. It logs four numbers after each read.

| Log word | Meaning |
| --- | --- |
| `freshRead` | Milliseconds to read and encode the screen after Android's cache was cleared |
| `cachedRead` | The same when Android could reuse what had not changed |
| `viewsRead` | Views asked for. More than 6,000 means the screen was cut |
| `nodesSent` | Elements in the last snapshot |

1. Install the traced service as the [install steps](install.md) describe,
   restart Android, unlock it and turn the trace on.

   ```sh
   adb -s "$SERIAL" shell setprop log.tag.EmulatteLab DEBUG
   ```

2. Make a page of tiny buttons. Android offers each one as a view, and all of
   them fit on one screen. An element scrolled out of sight counts as read but
   is not sent, so an ordinary long table would not do.

   ```sh
   page() {
     python3 - "$1" "${2:-0}" > "$LAB/views-$1-${2:-0}.html" <<'PY'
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
   page 95
   page 25
   page 95 56
   ```

   The last page has 56 Japanese characters in each button, close to the 1 MiB
   of text that one snapshot can carry.

3. In Android, open **Files**, then **Downloads**, then `views-95-0.html` with
   HTML Viewer. Leave it in front on Android System, which is display 0.

4. In a second Terminal window, start one watch and keep it running.

   ```sh
   python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" \
     watch 0 --allow-accessibility > "$LAB/views.jsonl"
   ```

5. Check that the screen is as large as intended. `nodes` should be between
   5,700 and 6,000 and `truncated` false. If it was cut, make a page with fewer
   rows. If far fewer arrived, the display is too small to show them all.

   ```sh
   python3 - "$LAB/views.jsonl" <<'PY'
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
   measure() {
     adb -s "$SERIAL" logcat -c
     (for second in 1 2 3 4 5 6 7 8 9 10; do heap; sleep 1; done) > "$LAB/heap.txt" &
     adb -s "$SERIAL" shell "timeout 10 sh -c 'while :; do $1; done'"
     adb -s "$SERIAL" logcat -d -v raw -s EmulatteLab:D > "$LAB/during.txt"
     sleep 15
     adb -s "$SERIAL" logcat -d -v raw -s EmulatteLab:D > "$LAB/after.txt"
     python3 - "$LAB/during.txt" "$LAB/after.txt" <<'PY'
   import re, statistics, sys
   def read(path):
       rows = re.findall(r"(?m)^0 (freshRead|cachedRead|viewsRead|nodesSent) (\d+)$", open(path).read())
       return {k: [int(v) for name, v in rows if name == k] for k in ("freshRead", "cachedRead", "viewsRead", "nodesSent")}
   during, after = read(sys.argv[1]), read(sys.argv[2])
   busy = during["freshRead"] + during["cachedRead"]
   most = (10_500 + max(busy, default=0)) // 2
   print(f"reads in ten seconds {len(busy)}, {sum(busy)} ms in all,",
         "rest rule holds" if sum(busy) <= most else f"REST RULE BROKEN, expected at most {most}")
   for kind, values in after.items():
       print(kind, f"{len(values)} median {statistics.median(values):g} largest {max(values)}" if values else "none")
   PY
     wait
     echo "heap: size, in use and free are the last three numbers, in KB"
     sort "$LAB/heap.txt" | uniq
   }
   echo "tapping";   measure "input tap $X $Y; sleep 0.1"
   echo "scrolling"; measure "input swipe $X 1500 $X 1400 80; input swipe $X 1400 $X 1500 80"
   adb -s "$SERIAL" logcat -d | grep -E 'OutOfMemoryError|Process org.local.emulatte.guest .*died'
   ```

7. Open `views-95-56.html` and repeat steps 5 and 6. Write down the largest heap
   in use. The service may use 192 MiB in all, which is 196,608 KB.

8. Open `views-25-0.html` and repeat steps 5 and 6. It has 1,500 buttons, the old
   limit, and shows how the time grows.

Take the largest median read for 95 rows, over both pages, fresh and cached,
tapping and scrolling. Call it T.

| Result | What to do |
| --- | --- |
| T is at most 650 ms | Keep 6,000 |
| T is more than 650 ms | Lower the limit to 6,000 × 650 ÷ T, rounded down to 500, but not below 1,500 |
| A memory error, or the service died | Lower the limit whatever T is |
| More than 147,456 KB of heap in use, three quarters of it | Report it before the limit lands. Shared files need another eighth |
| `REST RULE BROKEN` | Reads took more than half the time. Report it as a bug |

A change can wait for the end of one read and an equal rest before the read
that finds it. So VoiceOver can be three reads late. 650 ms keeps that under
two seconds. That bound is our choice, not Android's.

## Try both with VoiceOver

Allow 10 minutes. Stop the watch from the last check. In the Mac app, turn on
accessibility sharing and VoiceOver, and approve it for this disposable guest.

1. Install the lab app and open its long text, one Android text view of 9,000
   characters with a link near the start.

   ```sh
   adb -s "$SERIAL" install -r -t -g "$LAB/apks/EmulatteLab.apk"
   adb -s "$SERIAL" shell am start -W -n org.local.emulatte.lab/.LabActivity --es case long-text
   ```

2. Move VoiceOver to the text. Find **Terms** with the Links rotor or as the next
   item, then press it. The text must change to **Opened terms**. Write down how
   you reached it.
3. Make a table of 1,600 rows and open it in HTML Viewer. Its rows sit twenty
   across, because Android sends only what is on screen.

   ```sh
   python3 - > "$LAB/table.html" <<'PY'
   print("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
         "<title>Table</title><style>body{margin:0}div[role=table]{display:grid;height:85vh;"
         "grid-template-columns:repeat(20,1fr);font-size:4px;overflow:hidden}</style>"
         "<div role=table aria-label=Rows aria-rowcount=1600 aria-colcount=1>")
   print("".join(f"<div role=row aria-rowindex={n}><span role=cell aria-colindex=1>Value {n}</span></div>"
                 for n in range(1, 1_601)), "</div>")
   PY
   adb -s "$SERIAL" push "$LAB/table.html" /sdcard/Download/
   ```

4. Move VoiceOver into the table and to its last cell, **Value 1600**. Move up
   and down with VO-Up Arrow and VO-Down Arrow. It must go from row to row
   there, as it does at the top of the table.

## Clean up

Turn the trace off with `adb -s "$SERIAL" shell setprop log.tag.EmulatteLab ''`,
stop sharing the folder in the Mac app and discard the guest. Then delete the
folder that you named in `LAB`.
