# Security

## Report a vulnerability

Use GitHub's private vulnerability reporting. Open the repository's **Security** tab and choose **Report a vulnerability**, or go to the [report form](https://github.com/C-Nucifora/Emulatte/security/advisories/new).

Keep the details out of public issues and pull requests. If the form is not available, open an issue that asks for a private way to report. Say nothing else about the problem there.

Include what you can of the following.

- The commit you built
- The Mac model and macOS version
- Which engine you ran, `avo-vmm` or `avo-vmm-dev`
- How you made the Android image
- Steps that show the problem

There are no releases, so check your report against `main`.

## Gaps we already know about

We know about these. A report is still welcome if you find that one of them reaches further than described.

- A [repacked development image](Android/Image/remix/README.md) starts adb, may accept unauthenticated connections and is signed with public test keys.
- The engine does not verify the boot images yet. It reports an [unlocked boot state](Android/Image/release/README.md#verified-boot) to Android.
- The verified boot check is not merged and has known gaps.
- Files in the app's support folder are not protected from other programs that run as your user.
- Android uses software KeyMint and Gatekeeper, which give [no hardware-backed attestation](Android/Image/README.md#release-and-data-safety).
- Android apps can reach [servers on your Mac](Tools/Engine/README.md#access-to-the-macs-own-servers) that listen on all network addresses.
