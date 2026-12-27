# Security

## Report a vulnerability

Use GitHub's private vulnerability reporting. Open the repository's **Security** tab and choose **Report a vulnerability**, or go to the [report form](https://github.com/C-Nucifora/Emulatte/security/advisories/new).

Keep the details out of public issues and pull requests. If the form is not available, open an issue that asks for a private way to report. Say nothing else about the problem there.

Before attaching logs or a diagnostics archive, [check what they can contain](Docs/Privacy.md#diagnostics) and remove personal information.

Include what you can of the following.

- The commit you built
- The Mac model and macOS version
- Which engine you ran, `avo-vmm` or `avo-vmm-dev`
- How you made the Android image
- Steps that show the problem

There are no releases, so check your report against `main`.

## Gaps we already know about

We know about these. A report is still welcome if you find that one of them reaches further than described.

- A [repacked development image](Android/Image/remix/README.md) starts adb, may accept unauthenticated connections and is signed with public test keys. It saves Android logs on the Mac. Release images omit this stream unless built for a lab with `--lab-only-keep-log-stream`.
- The developer engine, `avo-vmm-dev`, skips [verified boot](Tools/Engine/README.md#verified-boot) and reports an unlocked boot state. The standard engine, `avo-vmm`, checks images against the supplied public key.
- Files in the app's support folder are not protected from other programs that run as your user.
- The current release engine uses [connections passed by the app](Tools/Engine/README.md#connections-from-the-app). The developer engine and some older engines also expose [sockets](Docs/Privacy.md#running-sessions) that other programs running as your Mac user can use to control Android.
- Programs running as your Mac user can read [pictures in named shared memory](Docs/Privacy.md#pictures-and-sound). Earlier engines also put speaker audio there.
- Android uses software KeyMint and Gatekeeper, which give [no hardware-backed attestation](Android/Image/README.md#release-and-data-safety).
- Enabling [local network access](Docs/Privacy.md#what-android-can-reach) lets Android apps reach services on your Mac's network addresses. Both engines block this by default.
- Emulatte's [capture restrictions](Docs/Privacy.md#accessibility-and-screen-capture) don't prevent other Mac tools from recording an Android window. With permission, the accessibility bridge can read text in protected windows and private notifications in the open notification shade. You can withdraw permission in Emulatte Settings.
