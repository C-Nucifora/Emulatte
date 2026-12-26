# Fix an installation problem

Read the detail under the message in **Installer**. You can review files while Android is stopped, but Android must be running and unlocked to install them.

| What you see | What to do |
| --- | --- |
| **Cannot read this package** | Check that the download finished. Get a fresh copy if the checksum fails or a file is missing. Encrypted archives and some compression methods aren't supported. |
| **Cannot read this package** followed by **The package is invalid. The game data in this file is damaged.** | Emulatte stopped before sending the game data to Android. Download a fresh copy of the complete XAPK from the publisher. |
| **The package has no base APK.** | Select the base APK and its matching splits together. A split alone isn't a complete app. |
| **Installation unavailable** | Read the compatibility warning. For a processor mismatch, get the arm64-v8a build. If the minimum Android API is too high, look for a compatible version. For unsupported asset packs, get a build that includes the packs at install time. |
| **Choose an XAPK that includes the game data.** | Get the complete XAPK from the publisher. Don't select a loose OBB with the APK. |
| **Installation was cancelled in Android.** | Choose **Install Again…** if offered and approve the new prompt in **Android System**. |
| **No launcher listed for this package.** | The package has no entry in the app list. Check Android Settings before trying another installation. |

If Android disconnects or Emulatte stops waiting, the installation may still finish. Click **Refresh Applications** and check the installed version before trying again. The same applies if you click **Cancel** after confirming in Android.

If copying game data stops, the app and any completed files stay installed. Free space in Android if needed. If the message asks for permission, click **Open Guest Service Settings**. Open **Install unknown apps** and allow this source. Restart Android if prompted. Use **Install Again…** to restart the copy.

[Install an app](Install.md) · [User guide](README.md)
