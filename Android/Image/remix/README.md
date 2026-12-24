# Repack a development image

Use a disposable instance on an isolated network. Never distribute these images or put personal data in them. The stock Android 17 Cuttlefish `userdebug` build starts adb automatically, sets port 5555 and may accept unauthenticated connections. Anyone can use its public test keys.

## Build on Linux

Use x86-64 Linux with a case-sensitive filesystem that supports sparse files and hard links. Allow about 30 GB free for the first run. You need Python 3.10 or newer, Bash, curl, GNU tar, gzip, zip, unzip, coreutils, diffutils, binutils and OpenSSL. The tool downloads its own JDK, Android tools, platform classes and test keys. It needs no root access or AOSP checkout.

Run from the Emulatte root. Choose a private directory outside the repository.

```sh
work="$HOME/emulatte-dev"
Android/Image/remix/remix.py "$work"
```

The command prints nine SHA-256 values and the path to a new `images-17174557-*` folder. Copy that folder to the Mac and [boot a fresh instance](../README.md#boot-on-apple-silicon). Keep the files together. Never copy the userdata template over an existing disk.

Each run reads the checkout, including uncommitted edits. It checks every input against [inputs.ini](inputs.ini) before unpacking anything. Downloads go under `$work/cache`. If curl fails through a proxy it retries directly over HTTPS. A digest mismatch stops the run. Check the source before removing a bad cached file. A failed build leaves previous image folders alone. Remove old folders when you no longer need them.

The equivalent explicit command is

```sh
Android/Image/remix/remix.py --build 17174557 \
  --target aosp_cf_arm64_only_phone-userdebug "$work"
```

Only pinned pairs work. For another compatible CI build, add a section with the image, target-files and OTA tools URLs and SHA-256 values. Check the archive names, EROFS layout, AVB chains, platform signer and policy versions before changing the default. The tool assumes Android 17 arm64, virtual A/B and this Cuttlefish partition layout.

On the 12.9 GB Ubuntu builder two runs with cached downloads took 91 and 101 seconds. The first run also transfers about 5.7 GB. Download time depends on the connection.

| Step | Seconds |
| --- | ---: |
| Check hashes and unpack tools | 18 |
| Build and sign both APKs | 2 |
| Unpack stock, install files and compile policy | 32 |
| Rebuild EROFS, sign and assemble super | 6 |
| Read back, verify and hash images | 33 to 42 |

## Update the guest service

For a guest already running this development image, build just the APK on Linux.

```sh
Android/Image/remix/guest.sh "$work"
```

This took 16 to 18 seconds with cached inputs. It skips the image and OTA tools, but still needs the target-files archive for the stock framework. It replaces `$work/EmulatteGuestService.apk` and prints the install and reboot commands. Run them on the machine with adb connected to the intended guest. Copy the APK there first if needed.

```sh
adb install -r --allow-persistent "$work/EmulatteGuestService.apk" && adb reboot
```

Android 17 requires `--allow-persistent` for this update on userdebug. Unlock user 0 after reboot. The package manager stores the signed update on the data partition. It needs the same package and signer as the preinstalled app. Use it for Java, resources and the bundled JNI library. It cannot add a privileged app to the base image, grant new allowlisted permissions, change SELinux rules or replace partition files. Repack for those changes. An installed update can mask a new system APK when reusing userdata.

## Add a payload

Edit [payload.json](payload.json). Source paths start at the checkout root. The tool rebuilds only affected logical partitions. Destinations start with `system_ext`, `product` or `vendor`.

- Add a `files` entry such as `{"source":"Android/Audio/policy.xml","destination":"vendor/etc/audio_policy_configuration.xml"}`. Existing paths keep their stock filesystem configuration. New files use root ownership and mode 0644, directories 0755. The stock file contexts supply labels. Check that a loose file is actually used on this device, especially when an APEX provides the same service.
- Set `properties` to a partition map such as `{"product":{"persist.example.enabled":"true"}}`. Use string values. This replaces matching assignments in that partition's build.prop and appends missing ones. Other partitions and saved persistent settings may override them.
- Add an `overlays` entry such as `{"name":"LocalDefaults","package":"org.local.defaults","partition":"product","resources":"Android/Defaults/res","priority":500}`. Supply an Android resource directory. The tool generates a static overlay targeting `android` by default. Set `target` for a different package. Priority defaults to 999. Check activation in the running guest.
- Add an `apps` entry such as `{"name":"LocalIme","source":"Android/Ime","partition":"system_ext","allowlist":"Android/Ime/grants.xml"}`. Supply AndroidManifest.xml, Java under src and optional res. The tool signs the APK with the platform key and puts it in priv-app. The optional permissions XML must name the manifest package. Grants merge into the same partition's privapp-permissions file for that package. Conflicting grants and denials fail. Only GuestService has a native build step.
- Append paths to `policy` for system_ext rules and app mappings. Use CIL files ending in `.cil`, files named `seapp_contexts`, or the small TE subset used by GuestService. The translator accepts a type with one attribute, typeattribute, app_domain and simple allow rules. It rejects unknown syntax. [app_domain.cil](app_domain.cil) expands the userdebug app_domain and userfaultfd_use macros at [system/sepolicy 7e7e42e3](https://android.googlesource.com/platform/system/sepolicy/+/7e7e42e3ff01369c815bc4d4bd9d80e032f92d2b/public/te_macros). Review it when changing builds.

The Java build uses JDK 21 with Java 17 output and Robolectric's Android 17 platform classes. Build Tools 37.0.0 links against the stock framework. Both SDK levels are 37. D8 uses minimum API 36 because this version warns on 37. NDK r27d builds the arm64 library against API 35 with 16 KiB alignment.

## What the checks cover

The tool updates the system_ext CIL and mapping digest. The old ODM digest makes init compile split policy on each boot. The offline build runs secilc with neverallow checks before packing and again on the extracted result.

The repack omits the pvmfw descriptor because the Mac has no firmware disk. It signs the four vbmeta images with the AOSP test key. During assembly lpmake can print `Invalid sparse file format at header magic` while probing raw EROFS inputs. Check the command's exit status and final verification.

[verify-images.sh](../verify-images.md) checks the nine files and chain layout. The tool then unpacks the new super image, checks the AVB signatures, hashes and five chain slots, compares both slots against the assembly inputs and compares the extracted trees. It checks the four unchanged top-level images against target-files, APK signatures against the framework, alignment, JNI bytes and symbol, and the display overlay's mirroring value.

The original target-files ZIP describes stock. The repack produces no matching distribution archive. A boot test still needs to check grants, SELinux enforcement, service startup, overlay activation and touch routing. Use the [full source build](../README.md) for the player product, its adb settings and the composer resize patch. Repacking keeps Google's stock composer and product identity.

Run the offline tests without downloads from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Android
```
