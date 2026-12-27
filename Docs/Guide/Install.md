# Install an Android app

Use a package from a source you trust. Emulatte runs arm64 Android apps. If the app includes native code, look for **arm64-v8a**. A 32-bit-only or x86-only package won't work. Apps that depend on Google Play services may not work either.

## Choose the files

Choose **Help > Get Apps** for instructions. **Get F-Droid** downloads the installer for a catalogue of open source apps. You still approve the installation.

If you already have the files, open **Installer** and click **Choose Files…**, or drop them on **Installer**.

| What you have | What to choose |
| --- | --- |
| A single APK | Choose the APK. |
| Separate split APKs | Select the base APK and all matching splits from the same version together. |
| APKS or APKM | Choose the archive. Review **Selected APKs** and **Skipped splits**. |
| XAPK with extra game files | Choose the XAPK. Look under **Game data** for files that will be copied and **Not installed** for files left out. A loose OBB beside an APK won't work. |

## Approve the installation

1. Check the package name, version and **Requested permissions**. Android checks the app signature during installation. The signature doesn't cover extra game data. Only install an XAPK if you trust the source of those files.
2. Start or resume Android if prompted. Click **Install…**.
3. In **Android System**, unlock Android if necessary. Android may ask whether to allow Emulatte Guest Service to install apps. One-time approval covers this installation. If **Game data** lists files to copy, see below. Confirm the app itself.
4. Wait for any game data to finish copying. When you see **Installed**, click **Show Applications** if offered. Double-click the app to open it.

If the question disappears behind another window, click **Show Android System**. Right-click inside that window to go back if another Android app covers the question.

Copying extra game files requires ongoing permission for Emulatte Guest Service under **Install unknown apps**. Android still asks you to confirm each installation. If you prefer one-time approval, choose a package that doesn't need extra files. If copying stops, follow the [game data instructions](InstallProblems.md).

[Fix an installation problem](InstallProblems.md) · [Use app windows](Windows.md) · [User guide](README.md)
