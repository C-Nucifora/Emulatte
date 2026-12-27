# Save a diagnostic report

In the library choose **Help > Collect Diagnostics…**. Emulatte saves a ZIP where you choose. It doesn't upload it.

The ZIP can include Mac and display details, settings, Android status and update history, performance figures and up to 512 KiB from the end of each startup and system log that Emulatte collects.

1. Start with the optional boxes off. **Include recent crash reports** adds up to five reports. Including package names also keeps more lines about apps, websites and files.
2. For messages from Android apps, start and unlock Android. Select **Include Android logs with app names, account names and anything apps print**. The ZIP skips continuous Android logs. This option adds up to 512 KiB from the last five minutes.
3. Click **Collect**. Check **Android System** for a permission request. Emulatte waits up to a minute.
4. If you requested Android logs, review the filtered text before choosing **Save…**. If the log is unavailable, choose **Save Without Log…** to keep the rest of the report. Choose a location for the ZIP.

Android accepts one log request at a time. Emulatte waits up to 60 seconds. If the log reader reported its final size, even for no messages, wait 60 seconds after the request ends. If the reader stops before reporting the size, wait 360 seconds. If the guest service dies during collection, the six minutes start when it restarts. Time asleep doesn't count. Android remembers your answer to its permission prompt for one minute.

Open the ZIP and review every file before sharing it. Filters can miss names, account details and secrets.

## Command-line options

Run these only when you want their output. `--diagnostics <output.zip>` accepts `--include-apps` and `--include-crashes`. It never requests Android logs. In a build signed with Developer ID, this command collects only files on your Mac. It asks neither the engine nor Android for anything and says so on standard error. A development build asks the running Emulatte for engine counters, displays and, with `--include-apps`, package names. It gets data only, never a connection to Android.

Run these with the program inside `Emulatte.app`. App launchers and copies of the program outside the app refuse all three. `--probe` and `--inspect` work only in development builds, which have no Developer ID signature. `--probe <socket-folder>` prints app names, components and display details from a running Android to the terminal, even while Android is locked. `--inspect <package>` prints details of package files on your Mac, such as names, identifiers and permissions.

[Read about diagnostics and privacy](../Privacy.md#diagnostics) · [User guide](README.md)
