# Check the guest limits on a real guest

Two checks that no host test can make. The first shows that Android lets the
guest service follow the loops behind shared Mac files. The second measures how
long a screen with about 6,000 views takes to read. **Neither has been run yet.**
The steps come from the Android 17 sources.

Use a disposable development guest that allows `adb root`. Set `SERIAL`,
`RUNTIME` and `SOURCE` as in the [lab install steps](install.md). Discard the
guest afterwards.

## Shared files and their loop

Allow 15 minutes. This check needs the Mac app and the normal guest service.

1. On the Mac, make a folder with one file of 10 MB and share it with Android.

   ```sh
   mkdir "$HOME/loop-check"
   mkfile 10m "$HOME/loop-check/big.bin"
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

4. Break the loop with files open, ten files at a time, 100 in all. That is
   more than the 96 that one app may have open.

   ```sh
   cat > "$HOME/loop-check.sh" <<'SH'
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
   adb -s "$SERIAL" push "$HOME/loop-check.sh" /data/local/tmp/loop-check.sh
   adb -s "$SERIAL" shell sh /data/local/tmp/loop-check.sh "'$DOCS/document/$FILE'"
   echo "after:"; look
   adb -s "$SERIAL" logcat -d -s EmulatteGuestService:W | grep 'loop thread'
   ```

   `umount` can report that the mount is busy. It has still cut the connection.

| Read | Pass | Fail |
| --- | --- | --- |
| `held:` in step 3 | One `mac-folder-loop` thread, and `big.bin` open on the Mac | `FuseAppLoop` means Android refused the hidden call and the service fell back |
| `closed:` in step 3 | Neither | Either one is still there |
| Last number in step 4 | `10485760` | `0`, or an error. The lost files still count |
| `after:` in step 4 | Neither | `big.bin` is still open on the Mac |
| Log line in step 4 | None | A line that says Android refused the loop thread |

If `held:` shows neither thread, the file was not held. Repeat step 3 before
reading the rest. If a round ends without a mount to cut, raise its `sleep 12`
and its `sleep 20` by the same amount.

## Read about 6,000 views

Allow 20 minutes. Keep Android System open in the Mac app, and leave VoiceOver
and accessibility sharing off, because Android serves one session at a time.
This check needs the traced guest service, `EmulatteGuestService-lab.apk` from the lab bundle, which exists only
for development images. It logs four numbers after each read.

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
     python3 - "$1" > "$HOME/views-$1.html" <<'PY'
   import sys
   rows = int(sys.argv[1])
   print("<!doctype html><meta name=viewport content='width=device-width'><title>Views</title><style>"
         "body{margin:0;height:110vh}input{display:block;width:100vw;height:10vh;margin:0}"
         "div{display:grid;grid-template-columns:repeat(60,1fr);height:80vh}"
         "button{padding:0;border:0;overflow:hidden;font-size:4px;min-width:0;min-height:0}</style>"
         "<input type=checkbox aria-label=Change><div>")
   print("".join(f"<button>{n}</button>" for n in range(rows * 60)), "</div>")
   PY
     adb -s "$SERIAL" push "$HOME/views-$1.html" /sdcard/Download/
   }
   page 95
   page 25
   ```

3. In Android, open **Files**, then **Downloads**, then `views-95.html` with
   HTML Viewer. Leave it in front on Android System, which is display 0.

4. In a second Terminal window, start one watch and keep it running.

   ```sh
   python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" \
     watch 0 --allow-accessibility > "$HOME/views.jsonl"
   ```

5. Check that the screen is as large as intended. `nodes` should be between
   5,700 and 6,000 and `truncated` false. If it was cut, make a page with fewer
   rows. If far fewer arrived, the display is too small to show them all. Put
   the two numbers after `tap` in `X` and `Y`.

   ```sh
   python3 - "$HOME/views.jsonl" <<'PY'
   import json, sys
   shot = [r for r in map(json.loads, open(sys.argv[1])) if r.get("event") == "snapshot"][-1]
   box = next(n["bounds"] for n in shot["nodes"] if n["role"] == "checkbox")
   print("nodes", len(shot["nodes"]), "truncated", shot["truncated"],
         "tap", (box[0] + box[2]) // 2, (box[1] + box[3]) // 2)
   PY
   X=540 Y=300
   ```

6. Measure ten seconds of taps and ten of scrolling. Android reads a scrolling
   window one view at a time, so expect scrolling to be the slowest.

   ```sh
   measure() {
     adb -s "$SERIAL" logcat -c
     adb -s "$SERIAL" shell "timeout 10 sh -c 'while :; do $1; done'"
     adb -s "$SERIAL" logcat -d -v raw -s EmulatteLab:D > "$HOME/during.txt"
     sleep 15
     adb -s "$SERIAL" logcat -d -v raw -s EmulatteLab:D > "$HOME/after.txt"
     python3 - "$HOME/during.txt" "$HOME/after.txt" <<'PY'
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
   }
   echo "tapping";   measure "input tap $X $Y; sleep 0.1"
   echo "scrolling"; measure "input swipe $X 1500 $X 1400 80; input swipe $X 1400 $X 1500 80"
   adb -s "$SERIAL" logcat -d | grep -E 'OutOfMemoryError|Process org.local.emulatte.guest .*died'
   ```

7. Open `views-25.html` and repeat steps 5 and 6. It has 1,500 buttons, the old
   limit, and shows how the time grows.

Take the largest of the four medians for 95 rows, fresh and cached, tapping and
scrolling. Call it T.

| Result | What to do |
| --- | --- |
| T is at most 650 ms | Keep 6,000 |
| T is more than 650 ms | Lower the limit to 6,000 × 650 ÷ T, rounded down to 500, but not below 1,500 |
| A memory error, or the service died | Lower the limit whatever T is |
| `REST RULE BROKEN` | Reads took more than half the time. Report it as a bug |

A change can wait for the end of one read and an equal rest before the read
that finds it. So VoiceOver can be three reads late. 650 ms keeps that under
two seconds. That bound is our choice, not Android's.

Turn the trace off with `setprop log.tag.EmulatteLab ''` and remove the files
from both machines.
