# Review what Android can access

Unlock Android before you share anything. If you switched users in Android, switch back to the main user. Until Android can confirm that user is active and unlocked, it blocks clipboard transfers, files, shared folders, notifications, accessibility access and log requests. It still sends your Mac the list of apps and their details.

Turning off sharing can't take back data an app has already received.

## Check your choices

- In **Sharing**, review [clipboard sync](Clipboard.md), the [shared folder](Folder.md), [camera and microphone](Camera.md), [location](Location.md) and [notifications](Notifications.md). Each starts off on a new instance.
- Under **Sharing > Local network**, **Allow Android apps to reach your local network** starts off. Enabling it lets Android apps reach nearby devices and network services on your Mac. Restart Android after changing it. Blocking local access still lets Android use the Mac's DNS server.
- Under **Android Runtime > Android accessibility**, check whether macOS can read Android text and use controls. This permission is separate from notification mirroring.

## Know what stays on your Mac

Other programs running as your Mac user can read pictures that Android puts in shared memory. Both current engines keep speaker audio out of that memory. Older engines kept about ten seconds of sound there even when muted.

Choose **Android > Stop Android** when you're done. After a crash or forced stop, [pictures can remain in shared memory](../Privacy.md#pictures-and-sound) until you restart your Mac.

The current release engine takes connections directly from Emulatte. The developer engine and some older engines also let other programs running as your Mac user [control Android](../Privacy.md#running-sessions). If you connected to a running engine, **Disconnect** leaves Android running.

You can't turn off the startup, kernel and engine logs. Release images don't copy Android's app and system logs to your Mac unless you ask for them in a diagnostic report.

## Screenshots and recordings

Emulatte doesn't offer screenshots or recordings of Android windows. Android can leave passwords visible in captured frames, even when it hides other protected content. The editor leaves its preview blank. You can still [place controls over the live game](Controls.md#move-controls-over-the-game). Other Mac tools may still share the visible window.

## Development images

This section does not apply to release images. Use a release image to avoid these logs. Development images write Android's app and system logs, including installed app names, to the instance folder without a request from you.

Read the [full privacy page](../Privacy.md) for saved data, logs and removal.

[User guide](README.md)
