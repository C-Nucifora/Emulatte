# Check shared file limits on Android

Check that a normal save reaches the Mac, an interrupted replacement leaves the
original intact and a broken Android file loop releases its files. Then measure
the guest service's heap at the [per-app limit](../../Android/GuestService/README.md#mac-folder).

## Set up

Use a disposable development guest that allows `adb root`. These checks force
Android to unmount AppFuse filesystems. Close other apps in the guest first.

Follow **steps 1 to 4** of the [shared folder setup](folder-saves.md#set-up).
They set `SOURCE`, `SERIAL` and `LAB`, create an empty `$LAB/shared`, check the
bundle against the commit, build the Mac app and install both APKs. You can
also [build the bundle on Linux](README.md#collect-binaries-on-a-builder).
Skip the PIN and the sample files. Keep the same Terminal session. After
restarting Android in the Mac app, reconnect `adb` and unlock Android.

## Shared files and their loop

Allow 20 minutes. If the service restarts, share the folder again and repeat
the queries in step 2.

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
   adb -s "$SERIAL" logcat -d -s EmulatteGuestService:W | grep 'loop thread'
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

## Clean up

Stop sharing the folder in the Mac app, discard the disposable guest and
delete the test folder you created in `LAB`.
