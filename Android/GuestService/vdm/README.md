# Android virtual windows

The optional guest service creates one virtual device per host session. Each window gets a private trusted display, touchscreen, keyboard and image reader. Physical displays still work. Android System stays on display 0 for unlock and consent. Nothing starts a virtual device at boot.

Build a [lab image](../../Image/remix/README.md#virtual-windows) with `--vdm` or set `EMULATTE_VDM=true` for the [source build](../../Image/README.md#virtual-windows). Both options default to off. The release audit rejects the `vdm` feature. It also checks for the extra permissions and GPU policy even if the image omits the feature word. Run [Gate 2](Gate2.md) with `--image`. The [host contract](Host.md) describes control, events, replay, input and frame ownership. This integration still needs a device run.

## Permissions

The [supplement](AndroidManifest.xml) adds six permissions and declares the optional feature `android.software.companion_device_setup`. CDM checks the declaration even for self-managed associations. The Cuttlefish phone declares the feature in handheld_core_hardware.xml. Android combines the [extra grants](privapp-permissions-org.local.emulatte.guest-vdm.xml) with the existing system_ext allowlist.

| Permission | Source and use on Android 17 |
| --- | --- |
| `CAPTURE_VIDEO_OUTPUT` | [Platform signature permission](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/core/res/AndroidManifest.xml#7871) for the non-secure mirror used by `capture.frames`. |
| `REQUEST_COMPANION_SELF_MANAGED` | Signature or privileged. Create an association without device discovery. |
| `REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING` | Signature or privileged. Ask Android for the nearby streaming role. |
| `CREATE_VIRTUAL_DEVICE` | Internal or role. Create a virtual device for an association. |
| `ADD_TRUSTED_DISPLAY` | Signature or role. Create trusted displays with dedicated input and focus. |
| `SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE` | Signature, module or role. Receive keyguard changes. Android can also mark this privileged, so the allowlist includes it. |

There is no request for always-unlocked displays, unrestricted input injection or secure capture. Trust every process with access to the runtime sockets. Keep personal accounts out of lab images.

### Secure content

The service omits both `CAPTURE_SECURE_VIDEO_OUTPUT` and `VIRTUAL_DISPLAY_FLAG_SECURE`. A bank can show a blank sign-in screen. Protected video can be black even while its controls work. Android can also block older secure activities. Keep the physical path available and respect an app's restrictions there too.

Marking the display secure and requesting capture would let sensitive pixels reach the host, including previews, screenshots and saved test evidence. It would give no guarantee of DRM playback. Keep capture off until the product can protect that whole path. There is no switch to enable it.

### Association and policy

A first `vdm.session` requests a self-managed nearby streaming association. Android exempts self-managed requests from the foreground check. When CDM supplies an IntentSender the service opens the system dialog on display 0 and sends `pending`. Android asks to let Emulatte Guest Service stream apps and system features between the phone and Emulatte Mac. Review the listed permissions and approve or decline. No typing or shell is needed. On approval CDM grants the role and stores the association for user 0. The guest sends `ready` after device creation. A refusal ends the attempt. A later session reuses the association only while the app holds the role.

On `android-17.0.0_r2` the nearby streaming role is system-only. It has no default holder resource. Even a preassigned holder must pass the streaming profile's required confirmation in AssociationRequestsProcessor. The [overlay](overlay/frameworks/base/core/res/res/values/config.xml) names the development platform signer for eligible prompt exemptions. It cannot remove this self-managed dialog. A changed signer does not match that entry.

The certificate-based direct association API creates an ordinary association without a profile. The test-only skip-role API needs another permission and an insecure keyguard and grants no role. A boot command in the shell domain could use the gate's private shell interface to create an association, but that would grant streaming without the person's consent. The image leaves the decision to Android. Only the historical userdebug setup script uses that interface. Check the dialog, role and second connection on a clean image before relying on them.

Every display starts with custom activity policy. The guest exempts the requested package, the permission controller, the Android chooser, the framework ResolverActivity and system handlers for OPEN_DOCUMENT. The separate cross-task rule stays at its default because it would block exempt destinations too. Registering an intent interceptor would consume links before Android creates a replayable sender. Instead the blocked callback keeps the original sender in the guest. A result-bearing launch may have no sender. An unexempted picker can still fail. The guest keeps the newest 32 replay tickets of a source window and drops older ones.

The device keeps the default clipboard policy, so Android gives it a clipboard of its own. The existing clipboard operations use the default device's clipboard and do not reach apps in virtual windows. A custom POLICY_TYPE_CLIPBOARD shares one clipboard and requires every display to be trusted.

### Input

The guest reports full pressure and a one pixel contact with every touch down and move. The virtual touchscreen registers a pressure axis, and InputReader treats a pointer without pressure on such a device as a hover. Android accepts a key or touch command even when the uinput layer later drops the event, for example an unsupported key code or a second down for one pointer. The reply is still `ok:true` and logcat has the reason.

### Lock detection

The guest applies [SharingState](../README.md#lock-state) on entry, before commands and before each write. A device lock or a showing keyguard means `locked`. The only exception is a nonsecure keyguard on images that disable swipe. A failed query or unavailable user gives `unavailable`.

Display 0 must also be on. Its own listener ends the session on sleep, doze or removal, even when a separate virtual display group keeps the rest of Android awake. A keyguard listener checks sharing again on every change. Screen-off and user-background broadcasts also stop streams. The callbacks shut down the sockets directly so an idle read, a blocked write or an outstanding frame release cannot hold the session open. The control thread removes the listeners on exit.

The platform sets own focus, touch support and destroy-content-on-removal. It defaults to 50 virtual displays per owner UID and 100 system-wide. The guest adds no window-count limit. Memory, SurfaceFlinger, guest input devices and host texture dimensions can bind first. Each CPU copy moves four bytes per pixel before vsock framing. A stalled consumer holds one image while a newer pending image replaces its predecessor. Releasing the current image is the engine's responsibility. Closing the control stream ends every frame stream of its session.

### Image contents

Only the option adds [Java sources](src), the [dispatch cases](dispatch.sed), the manifest supplement and the second JNI library. Soong and the repacker insert those cases into a generated copy of RequestHandler. The base source and APK stay unchanged. The repacker reads the [payload fragment](payload.json), builds the overlay and installs the XML and [policy](sepolicy/private/player_guest_vdm.te). Verify effective overlay values and AVCs after boot.

Cuttlefish labels /dev/dri and renderD128 with gpu_device and gives the render node mode 0666. The policy fragment permits directory search and read/write open with ioctl for PRIME import and resource lookup. These permissions are already inherited on the tag through appdomain, technical_debt.cil and gpu_sphal_domain.te. The explicit subset documents the dependency for repacks. The rules name the SELinux type, so they also cover other nodes with that type. File modes and ioctl restrictions still apply.

## Pinned source checks

All paths below use the tag `refs/tags/android-17.0.0_r2`.

- [Framework](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/) files include core/res/AndroidManifest.xml, core/res/res/values/config.xml and services/core/java/com/android/server/{SystemConfig.java,display/DisplayManagerService.java,display/VirtualDisplayAdapter.java,wm/ActivityStarter.java,pm/InstallPackageHelper.java,pm/PackageManagerShellCommand.java}. PermissionPolicy.kt under services/permission exempts updated system apps from the privapp allowlist check when no explicit entry exists. The development update still needs the platform signer. In am/ProcessList.java a package update skips persistent processes, so the old service keeps running until it is stopped or the guest reboots. power/PowerManagerService.java decides the screen-off broadcast described above.
- [Companion service](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/companion/java/com/android/server/companion/) files include CompanionDeviceShellCommand, association/AssociationRequestsProcessor, utils/PackageUtils, virtual/VirtualDeviceManagerService, VirtualDeviceImpl and GenericWindowPolicyController. Check packages/CompanionDeviceManager's CompanionAssociationActivity for the UI. The cmd_options flag occurs only in trunk_staging in [build/release](https://android.googlesource.com/platform/build/release/+/refs/tags/android-17.0.0_r2/aconfig/).
- [Role definitions](https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/res/xml/roles.xml) and role-controller behaviors v33/CompanionDeviceAppStreamingRoleBehavior and v34/CompanionDeviceNearbyDeviceStreamingRoleBehavior distinguish the two system-only roles.
- [Cuttlefish](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/) graphics/sepolicy/file_contexts and config/ueventd.rc identify the render node. [Platform policy](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/) defines gpu_device in public/device.te and service types in public/service.te.
- [NdkImageReader.cpp](https://android.googlesource.com/platform/frameworks/av/+/refs/tags/android-17.0.0_r2/media/ndk/NdkImageReader.cpp) waits for acquisition fences on the synchronous path. [gfxstream](https://android.googlesource.com/platform/hardware/google/gfxstream/+/refs/tags/android-17.0.0_r2/guest/gralloc_cb/include/gralloc_cb_bp.h) defines the validated Goldfish hostHandle. On minigbm [Mesa](https://android.googlesource.com/platform/external/mesa3d/+/refs/tags/android-17.0.0_r2/src/gfxstream/guest/) android/GrallocMinigbm.cpp and platform/drm/DrmVirtGpuDevice.cpp use the first plane FD and DRM resource info. The guest follows that path without linking vendor Mesa. If the system native-handle accessor is unavailable, the NDK socket export yields the first DMA-BUF descriptor. In [minigbm](https://android.googlesource.com/platform/external/minigbm/+/refs/tags/android-17.0.0_r2/virtgpu_virgl.c) mapping a rendered buffer asks the virtio-gpu device to transfer it from the host, so CPU frames depend on the engine's transfer path.
- In [frameworks/native](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/) libs/input/VirtualInputDevice.cpp registers the touchscreen's pressure axis and writes pressure only when an event carries it. services/inputflinger/reader/mapper/MultiTouchInputMapper.cpp marks a pointer as hovering when the device has that axis and the pressure is zero.
