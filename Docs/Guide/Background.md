# Choose when Android runs

Open **Android Runtime** in the library and find **Background activity**. Closing the library leaves Emulatte available from the menu bar.

- **Open at login** starts Emulatte when you log in to your Mac. If macOS asks, allow it in **System Settings > General > Login Items & Extensions**.
- **Keep Android ready** starts Android when Emulatte opens. Turn on both switches to start Android at login. With this option off, Android app windows stay closed when macOS reopens windows at login. You can still start an app from its Dock icon.
- **Pause Android when the last app closes** keeps Android in memory. Close the library and Android System too. Android pauses after 10 seconds if no install, transfer, shared folder or notification mirroring keeps it awake. Open an app to resume.

With **Keep Android ready** on, Android can also pause after 10 seconds under the same conditions, even if **Pause Android when the last app closes** is off. If you resume it yourself, it stays awake until you close an app.

To pause now, click **Pause** in **Android Runtime**. Android stops background work, including notifications. Click **Resume** to continue. To shut Android down, save your work and click **Stop**.

If your Mac runs low on memory, close the Android windows. Choose **Stop Android to Free Memory** from the menu bar icon if it appears.

When the Mac or its displays sleep, game controls release held inputs. When the Mac wakes, Emulatte checks the clock again for a running Android session.

[Use app windows](Windows.md) · [User guide](README.md)
