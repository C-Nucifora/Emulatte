# Fix an installation problem

Read the detail under the message in **Installer**. You can review files while Android is stopped, but Android must be running and unlocked to install them.

| What you see | What to do |
| --- | --- |
| **Cannot read this package** | Check that the download finished. Get a fresh copy if the checksum fails or a file is missing. Encrypted archives and some compression methods aren't supported. |
| **An APK changed or couldn’t be read.** | Click **Choose Files…** and select the package and any matching splits again. Review the new selection before installing. |
| **Cannot read this package** followed by **The package is invalid. The game data in this file is damaged.** | Emulatte stopped before sending the game data to Android. Download a fresh copy of the complete XAPK from the publisher. |
| **The package has no base APK.** | Select the base APK and its matching splits together. A split alone isn't a complete app. |
| **Installation unavailable** | Read the compatibility warning. For a processor mismatch, get the arm64-v8a build. If the minimum Android API is too high, look for a compatible version. For unsupported asset packs, get a build that includes the packs at install time. |
| **Choose a version that targets Android API 24 or later.** | Get a newer build from the publisher. The Android 17 image checks the target API on both installs and updates. An app with a lower minimum API can still work. |
| **Choose an XAPK that includes the game data.** | Get the complete XAPK from the publisher. Don't select a loose OBB with the APK. |
| **Installation was cancelled in Android.** | Choose **Install Again…** if offered and approve the new prompt in **Android System**. |
| **Android says this app is incompatible with this device.** | Check which Android versions and hardware the publisher supports. Another version of the app may work. |
| **Android couldn’t store this app.** | Check **Settings > Storage** in Android. Free up space there before you retry. |
| **Android rejected this package as invalid.** | Get a fresh copy from the publisher. If you selected several APKs, check that they all belong to the same release. |
| **Android found a conflict with an installed app.** | Check which version is installed and get the update from the same publisher. Removing the installed app can erase its data. |
| **The app changed before the game data finished copying.** | Check the installed version in Android Settings. Open the XAPK for that version. Files already copied stay in Android. |
| **Android blocked the installation.** | Open **Android System** and check for a message about the block. |
| **The installation timed out in Android.** | Click **Refresh Applications** and check the installed version before trying again. |
| **No launcher listed for this package.** | The package has no entry in the app list. Check Android Settings before trying another installation. |

If Android disconnects or Emulatte stops waiting, the installation may still finish. Click **Refresh Applications** and check the installed version before trying again. The same applies if you click **Cancel** after confirming in Android.

If copying game data stops, the app and any completed files stay installed. Free space in Android if needed. If the message asks for permission, click **Open Guest Service Settings**. Open **Install unknown apps** and allow this source. Restart Android if prompted. Use **Install Again…** to restart the copy.

[Install an app](Install.md) · [User guide](README.md)
