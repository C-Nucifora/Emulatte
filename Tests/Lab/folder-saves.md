# Check saves in a shared Mac folder

An Android app that fails to save must not damage the Mac's original. An app that
saves, closes and opens a file again must not be told that the file is busy. Host
tests use stand-ins for Android and the Mac. Only a real guest shows the order in
which Android passes on closed files. **Nobody has run these steps yet.**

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
   RUN=$(gh run list --repo C-Nucifora/Emulatte --workflow guest.yml \
     --commit "$COMMIT" --status success --limit 1 --json databaseId --jq '.[0].databaseId')
   gh run download "$RUN" --repo C-Nucifora/Emulatte --name emulatte-lab --dir "$LAB/apks"
   (cd "$LAB/apks" && shasum -a 256 -c SHA256SUMS && cat source-commit.txt && echo "$COMMIT")
   ```

3. Build the Mac app from the same commit. An older one ends the share when a save
   fails. Quit any other copy of Emulatte first.

   ```sh
   (cd "$SOURCE" && Tools/build-macos.sh)
   open "$SOURCE/build/Emulatte.app"
   ```

4. Start the instance. Put the new guest service and the lab app on it and restart
   Android.

   ```sh
   adb -s "$SERIAL" install -r --allow-persistent "$LAB/apks/EmulatteGuestService-lab.apk"
   adb -s "$SERIAL" install -t -g "$LAB/apks/EmulatteLab.apk"
   adb -s "$SERIAL" reboot
   adb -s "$SERIAL" wait-for-device
   until [ "$(adb -s "$SERIAL" shell getprop sys.boot_completed)" = 1 ]; do sleep 1; done
   ```

5. In the Mac app choose **Android > Show Android System**. In Android's **Settings**
   set a PIN as the screen lock. Pick one that you use nowhere else.

6. Make the files. Run this block again before you repeat any check.

   ```sh
   cd "$LAB/shared"
   for name in save passed held complete locked-sync {locked,cancelled}-{w,wt,rwt} side-{01..24}; do
     echo original > "$name.txt"
   done
   ls | wc -l
   ```

   It must print `35`.

7. In the Mac app open **Sharing > Shared folder**. Click **Choose Folder…**, select
   `shared` and click **Share Folder**.

8. Open the checks. They appear in the Android System window. Click **Choose folder**,
   open **Mac** in the picker's menu and allow access to the folder. The line
   `PASS folder: 35 files` must appear.

   ```sh
   adb -s "$SERIAL" logcat -c
   adb -s "$SERIAL" shell am start -n org.local.emulatte.lab/.SaveActivity
   ```

## Run

Click the buttons in this order. Wait for `PASS` or `FAIL` before the next one.
The newest line is at the top. Keep the app open until the end.

1. **Reopen under load** saves `save.txt`, closes it and opens it again at once, while
   24 other files are being closed. It does that 100 times.
2. **Pass a descriptor** gives a half saved file to a second process and closes its own
   copy. Opening the file again must fail after two seconds. Then the second process
   finishes the save.
3. **Cancel** saves half of a file, cancels the open and writes on. It does that for
   each of the three ways to replace a file.
4. **Lock** saves half of four files and all of a fifth. When it says **Lock Android
   now**, run this.

   ```sh
   adb -s "$SERIAL" shell input keyevent KEYCODE_SLEEP; sleep 2
   adb -s "$SERIAL" shell input keyevent KEYCODE_WAKEUP
   ```

   The app stays visible while Android is locked. When it says **Unlock Android now**,
   swipe up or press Return in the Android System window and enter the PIN.
5. **Hold a save** leaves half a save open. Now write to the same file as a second app.
   The first query prints the folder's `document_id` and the second one the ID of
   `held.txt`.

   ```sh
   adb -s "$SERIAL" root && adb -s "$SERIAL" wait-for-device
   DOCS=content://org.local.emulatte.guest.macfolder
   adb -s "$SERIAL" shell content query --uri "$DOCS/root"
   ROOT='paste the folder ID'
   adb -s "$SERIAL" shell content query --uri "$DOCS/document/$ROOT/children" | grep held.txt
   FILE='paste the file ID'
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
cat complete.txt passed.txt held.txt
ls -A | wc -l
```

| Read | Pass | Fail |
| --- | --- | --- |
| `reopen` | `PASS`, with a longest time under 2,000 ms | `refused after` means that Android held the app's own close back for longer than the guest waits. Keep the times |
| `passed` | `PASS`, refused after 2,000 ms or a little more | `refused after only` means that the guest did not wait |
| `cancelled` and `locked` | `PASS` | `went through` means that the guest took a write it had to refuse |
| `kept` lines | Seven, and no `DAMAGED` | **A Mac file was damaged. Stop and report it** |
| Error of `content write` | It contains `still being saved` | No error, or another one |
| `held.txt` while the save is held | `original` | Anything else |
| `complete.txt` | `complete` | The save was lost |
| `passed.txt` and `held.txt` at the end | `half of it, and the rest` | A part is missing |
| Last number | `35` | A higher one means that an unfinished save was left behind |

Report the lines in `results.txt`, the longest reopen time and any line that did not
pass. If a check says that a file `was used before`, make the files again.

## Clean up

Click **Stop Sharing** in the Mac app, quit Emulatte and remove the instance. Then
delete the folder you named in `LAB`.
