# Check saves in a shared Mac folder

An Android app that fails to save must not damage the Mac's original. An app that
saves, closes and opens a file again must not be told that the file is busy. Host
tests use stand-ins for Android and the Mac. Only a real guest shows the order in
which Android passes on closed files.

On 27 December 2026 the six Android checks in [Run](#run) passed twice on a
development instance. No original was damaged. In that run half of the 100 reopens
took 41 ms or less and the longest took 78 ms. A held file refused an open after 2,010 ms
and the same app's next open after 12 ms.

Allow 30 minutes. You need a Mac with a development instance, Xcode, `adb` and `gh`.
Use a disposable instance and erase it afterwards.

## Set up

1. Set these three. `SOURCE` is a checkout of the commit under test, `SERIAL` is the
   instance in `adb devices` and `LAB` is a new folder for everything these steps make.

   ```sh
   SOURCE='/path/to/Emulatte'
   SERIAL='the serial from adb devices'
   LAB='/path/to/a/new/folder'
   mkdir "$LAB" "$LAB/shared"
   ```

2. Fetch the APKs that the Android guest workflow built from that commit. The two
   commits it prints must be the same.

   ```sh
   COMMIT=$(git -C "$SOURCE" rev-parse HEAD)
   RUN=$(cd "$SOURCE" && gh run list --workflow guest.yml \
     --commit "$COMMIT" --status success --limit 1 --json databaseId --jq '.[0].databaseId')
   (cd "$SOURCE" && gh run download "$RUN" --name emulatte-lab --dir "$LAB/apks")
   (cd "$LAB/apks" && shasum -a 256 -c SHA256SUMS && cat source-commit.txt && echo "$COMMIT")
   ```

3. Build the Mac app from the same commit. An older one ends the share when a save
   fails. Quit any other copy of Emulatte first.

   ```sh
   (cd "$SOURCE" && Tools/build-macos.sh)
   open "$SOURCE/build/Emulatte.app"
   ```

4. Start the instance and connect `adb`. Put the new guest service and the lab app on it.

   ```sh
   adb -s "$SERIAL" install -r --allow-persistent "$LAB/apks/EmulatteGuestService-lab.apk"
   adb -s "$SERIAL" install -t -g "$LAB/apks/EmulatteLab.apk"
   ```

   Stop Android in the Mac app and start it again. This starts a new engine, so connect
   `adb` again in the same way. Do not use `adb reboot`. It ends the engine and its
   `adb` connection, and `adb wait-for-device` can then wait for ever.

5. Restart `adb` in Android as root and connect it once more, because this drops the
   connection too. The last line must print `1`. Then set a PIN of digits that you use
   nowhere else. It does not appear while you type it.

   ```sh
   adb -s "$SERIAL" root
   # Connect adb again here.
   adb -s "$SERIAL" shell getprop sys.boot_completed
   read -rs PIN
   adb -s "$SERIAL" shell locksettings set-pin "$PIN"
   ```

6. Make the files. Run this block again before you repeat any check.

   ```sh
   cd "$LAB/shared"
   for name in save passed held complete locked-sync {locked,cancelled}-{w,wt,rwt} side-{01..56}; do
     echo original > "$name.txt"
   done
   ls | wc -l
   ```

   It must print `67`.

7. In the Mac app open **Sharing > Shared folder**. Click **Choose Folder…**, select
   `shared` and click **Share Folder**.

8. Choose **Android > Show Android System** in the Mac app and open the checks. They
   appear in that window. Click **Choose folder**,
   open **Mac** in the picker's menu and allow access to the folder. The line
   `PASS folder: 67 files` must appear.

   ```sh
   adb -s "$SERIAL" logcat -c
   adb -s "$SERIAL" shell am start -n org.local.emulatte.lab/.SaveActivity
   ```

## Run

Click the buttons in this order. Wait for `PASS` or `FAIL` before the next one.
The newest line is at the top. Keep the app open until the end.

1. **Reopen under load** closes 56 saved files, then `save.txt`, and opens `save.txt`
   again at once. It does that 100 times. Android passes on 32 closes at a time, so 25
   have to wait, `save.txt` last, and the open should overtake it.
2. **Pass a descriptor** gives a half saved file to a second process and closes its own
   copy. It cancels one open of the file after half a second. The next open must fail
   after two seconds and the one after that at once. Then the second process finishes
   the save.
3. **Cancel** saves half of a file, cancels the open and writes on. It does that for
   each of the three ways to replace a file.
4. **Lock** saves half of four files and all of a fifth. When it says **Lock Android
   now**, run this.

   ```sh
   adb -s "$SERIAL" shell input keyevent KEYCODE_SLEEP; sleep 2
   adb -s "$SERIAL" shell input keyevent KEYCODE_WAKEUP
   ```

   The app stays visible while Android is locked. When it says **Unlock Android now**,
   click Android's Home button, because the app lies over the lock screen. Swipe up, type
   the PIN and press Return. The lock screen does not take pasted text. Then run the
   `am start` line from step 8 again. The app comes back with its results.
5. **Hold a save** leaves half a save open. Now read and write the same file as a second
   app. The first query prints the folder's `document_id` and the second one the ID and
   the size of `held.txt`. `content write` exits with 0 even when it is refused, so read
   its text.

   ```sh
   DOCS=content://org.local.emulatte.guest.macfolder
   adb -s "$SERIAL" shell content query --uri "$DOCS/root"
   ROOT='paste the folder ID'
   adb -s "$SERIAL" shell content query --uri "$DOCS/document/$ROOT/children" | grep held.txt
   FILE='paste the file ID'
   adb -s "$SERIAL" shell "content read --uri '$DOCS/document/$FILE'"; echo
   adb -s "$SERIAL" shell "echo second | content write --uri '$DOCS/document/$FILE'"
   cat "$LAB/shared/held.txt"
   ```

6. **Finish the save** completes it.

## Read the results

```sh
adb -s "$SERIAL" logcat -d -s EmulatteSaves:I | tee "$LAB/results.txt"
cd "$LAB/shared"
for name in locked-sync {locked,cancelled}-{w,wt,rwt}; do
  [ "$(cat "$name.txt")" = original ] && echo "kept $name" || echo "DAMAGED $name"
done
for name in complete passed held; do echo "$name: $(cat "$name.txt")"; done
ls -A | wc -l
```

| Read | Pass | Fail |
| --- | --- | --- |
| `reopen` | `PASS`. Keep both times | `refused after` means that Android held the app's own close back for longer than the guest waits. Keep the times |
| `passed` | `PASS`, cancelled after about 500 ms, refused after 2,000 ms or a little more and then at once | `refused after only` means that the guest did not wait, and `waited again` that it did so twice |
| `cancelled` and `locked` | `PASS` | `went through` means that the guest took a write it had to refuse |
| `kept` lines | Seven, and no `DAMAGED` | **A Mac file was damaged. Stop and report it** |
| Error of `content write` | It contains `still being saved` | No error, or another one |
| Listing and `content read` while the save is held | A size of 7 and `half of`, the new contents so far | The two do not match |
| `held.txt` on the Mac while the save is held | `original` | Anything else |
| `complete:` | `complete` | The save was lost |
| `passed:` and `held:` | `half of it, and the rest` | A part is missing |
| Last number | `67` | The shared folder gained or lost entries. This count excludes temporary storage. |

Report the lines in `results.txt`, the longest reopen time and any line that did not
pass. If a check says that a file `was used before`, make the files again.

## Check replacement warnings

Run these tests from the checkout on a Mac. They use disposable files and
simulate the drive refusing a swap or the guest losing a reply. They run
separately from the six Android checks above.

1. **Drive without atomic swaps.** Run the following command.

   ```sh
   swift test --filter 'aVolumeWithoutSwapsRefusesOnlyNonemptyReplacements|aRefusedSwapNeverFallsBackToRename|aMacSaveDuringAnUnsupportedSwapWins|anUnavailableSwapReportsFailureAndKeepsSharing'
   ```

   Check that a refused `truncate`, `sync` or `close` leaves the original in
   place and the share usable. An Android app may say it saved if the refusal
   came at close. On a drive without swap support, also try replacing a
   nonempty test file in an Android editor. Expect **Android couldn’t replace
   a shared file** on the Mac. Save under a new name and check both files.

   For a real volume test, use a disposable Mac OS Extended (HFS+) volume
   that reports no swap support. Check that a new text file appears, accepts
   writes, edits and appends, then keeps its bytes after a refused replacement.
   Repeat on an APFS volume with swaps and check that the replacement succeeds.
   If macOS marks ordinary files executable, as it can on exFAT, Emulatte
   excludes them before the replacement test.

2. **Missing confirmation after a successful swap.** Run the following command.

   ```sh
   swift test --filter 'anUnconfirmedSaveLeavesBothVersions|aConfirmedReplacementKeepsServingTheSameFolder|aFailedRecoveryDoesNotOfferAMissingPath|sameNamedSavesKeepTheirSharedPathsAfterDismissal|finderSkipsAMissingOrReusedLocation'
   ```

   The tests check both versions, the end of sharing and what the warning
   says when recovery fails. A simulated Android guest reads the receipt
   and stays connected without answering. The test advances the clock to
   the one-minute deadline. A separate check confirms the save, advances
   the clock and opens the file again on the same connection.
   The tests simulate Finder and remove their temporary files. They leave
   no warning open in the Mac app.

### Check the warning in the Mac app

Use a disposable development build and a fresh set of lab files. In that
build only, add the following line inside the `.saved` case in
[`GuestFolder.swift`](../../Shared/PlayerCore/GuestFolder.swift), immediately
before `try send(Reply(receipt: receipt))`. This simulates a lost connection
after the swap and before Android receives the reply.

```swift
if replacement.file.lastPathComponent == "held.txt" { throw GuestError.invalidReply }
```

1. Repeat [Set up](#set-up) with this build and a drive that supports atomic
   swaps. Click **Hold a save**, then **Finish the save**. Android may report
   a failure. Check that sharing ends and the Mac's `held.txt` contains
   `half of it, and the rest`.
2. In **Android didn’t confirm a shared file save**, note the temporary path.
   If the warning reports that recovery failed, record that result and stop
   the Finder check.
3. Dismiss the warning. Open **Sharing > Temporary save locations** and
   check both paths. Click **Show in Finder** and verify that the temporary
   file contains `original`. Click **Hide** and verify that the file remains.
4. Quit the test app. Remove the temporary test file and discard the modified
   build before running the usual checks again.

## Prove that the first check needs the wait

`PASS reopen` proves the wait only if an open does overtake a close. The order comes from
Android's sources. On 27 December 2026 the older service failed this check in its first
round on a real guest. To see it again, use the guest service
that the Android guest workflow built from `89e070b9`, before the wait. Run
52032395088 keeps its APKs until 27 March 2027. Both services have version code 1, so
Android takes the older one as a reinstall.

1. Fetch and install only the older guest service. Keep the lab app and the Mac app.
   The commit it prints must start with `89e070b9`.

   ```sh
   (cd "$SOURCE" && gh run download 52032395088 --name emulatte-lab --dir "$LAB/before")
   cat "$LAB/before/source-commit.txt"
   adb -s "$SERIAL" install -r --allow-persistent "$LAB/before/EmulatteGuestService-lab.apk"
   ```

2. Stop Android in the Mac app and start it again. With a PIN set, Android does not reach
   Running until it is unlocked, and `adb` cannot connect before that. Choose
   **Android > Show Android System**, swipe up and enter the PIN. When the library shows
   Running, connect `adb` again.
3. Make the files again as in step 6 of the set-up. Share the folder, open the checks and
   choose the folder again, as in steps 7 and 8.
4. Click **Reopen under load**. It must say `FAIL reopen` with `refused after`. If it
   passes, the first check says nothing about the wait. Report that with both times.

Then install `$LAB/apks/EmulatteGuestService-lab.apk` in the same way and restart Android,
or erase the instance.

## Clean up

Remove the PIN if you keep the instance for another run.

```sh
adb -s "$SERIAL" shell locksettings clear --old "$PIN"
unset PIN
```

Click **Stop Sharing** in the Mac app, quit Emulatte and remove the instance. Then
delete the folder you named in `LAB`.
