# Android virtual windows

This experiment gives one unlocked Mac session a VirtualDevice and one trusted display, touchscreen, keyboard and image reader per window. It runs only on request. It leaves Android System on physical display 0. No HWC or input port changes are required.

Use [Gate 2](Gate2.md) for the test APK, the scripted run and the interactive CPU previews. See the [host contract](Host.md) for control, events, replay, input and frame transport. The code has passed host compilation and tests. No Android device has run it.

## Android 17 integration

Soong merges the [supplemental manifest](AndroidManifest.xml) into EmulatteGuestService and installs the [extra privileged grants](privapp-permissions-org.local.emulatte.guest-vdm.xml) beside the existing XML on system_ext. SystemConfig accumulates entries for the same package. The second JNI library loads on the first window open. The base image does not include the optional overlay or extra policy file by default.

| Manifest entry | Protection at android-17.0.0_r2 and use |
| --- | --- |
| `android.software.companion_device_setup` | CDM checks that the app declares this feature. Cuttlefish phone inherits it from handheld_core_hardware.xml. |
| `REQUEST_COMPANION_SELF_MANAGED` | signature or privileged. Allows association without discovery. Included in the extra privapp XML. |
| `REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING` | signature or privileged. Requests the Mac's streaming profile. Included in the extra privapp XML. |
| `CREATE_VIRTUAL_DEVICE` | internal or role. The streaming role grants device creation for the associated package. |
| `ADD_TRUSTED_DISPLAY` | signature or role. Required for trusted displays with dedicated input and focus. |
| `CAPTURE_SECURE_VIDEO_OUTPUT` | signature or role. Allows secure displays and content from other UIDs. Use only on a trusted development host. |

The nearby streaming role qualifies for VDM without the app-streaming role's automatic notification-listener grant. The app keeps the existing lock checks. It does not request always-unlocked displays, task management, unrestricted event injection or direct uinput access. Treat the runtime directory and every host process with access to its sockets as trusted. A secure display can expose sensitive content. Do not use personal accounts in the test VM.

### Association and policy

The service reuses a self-managed nearby streaming association for user 0. On first request it submits a new one and opens Android's confirmation on display 0 if CDM returns a pending IntentSender. The [overlay](overlay/frameworks/base/core/res/res/values/config.xml) pairs the package with the SHA-256 digest of the tag's AOSP development platform certificate. Replace that digest for a different signer and preserve any existing package/certificate pairs in order.

The overlay alone does **not** establish promptless setup. AssociationRequestsProcessor puts both streaming profiles in its required-confirmation set. It computes the skip-prompt flag from the two arrays, subject to the framework's five-recent-associations-in-an-hour check. CompanionAssociationActivity's self-managed UI does not take the discovery flow's skip-prompt branch. Gate 2 uses the userdebug shell to grant the role and create the association directly. Run a separate clean-image test without those shell grants to judge the real consent flow.

Every display starts with custom activity policy. The guest exempts the requested package, the permission controller, the Android chooser, the framework ResolverActivity and system handlers for OPEN_DOCUMENT. The separate cross-task rule stays at its default because it would block exempt destinations too. Registering an intent interceptor would consume links before Android creates a replayable sender. Instead the blocked callback keeps the original sender in the guest. A result-bearing launch may have no sender. An unexempted picker can still fail. The guest keeps the newest 32 replay tickets of a source window and drops older ones.

The device keeps the default clipboard policy, so Android gives it a clipboard of its own. The existing clipboard operations use the default device's clipboard and do not reach apps in virtual windows. A custom POLICY_TYPE_CLIPBOARD shares one clipboard and requires every display to be trusted.

### Input

The guest reports full pressure and a one pixel contact with every touch down and move. The virtual touchscreen registers a pressure axis, and InputReader treats a pointer without pressure on such a device as a hover. Android accepts a key or touch command even when the uinput layer later drops the event, for example an unsupported key code or a second down for one pointer. The reply is still `ok:true` and logcat has the reason.

### Lock detection

The session ends itself on ACTION_SCREEN_OFF and ACTION_USER_BACKGROUND. Every write first checks that user 0 is unlocked and the keyguard is not showing. A stream opened while locked gets the error `locked`.

In the tag's PowerManagerService the screen-off broadcast follows the wakefulness of all display groups together. A virtual device's trusted displays form their own group. That group has no screen-off timeout unless VirtualDeviceParams sets one, and the sleep key only puts the default and adjacent groups to sleep. So display 0 can sleep while the windows stay awake, and no broadcast arrives. On an image without a lock screen nothing then ends the session. On an image with one, the keyguard check stops frames and replies at the next write, but an idle control stream stays open. A keyguard listener would close this gap. It needs SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE, which the streaming role can grant. No device has confirmed any of this.

The platform sets own focus, touch support and destroy-content-on-removal. It defaults to 50 virtual displays per owner UID and 100 system-wide. The PoC adds no window-count limit. Memory, SurfaceFlinger, guest input devices and host texture dimensions can bind first. Each CPU copy moves four bytes per pixel before vsock framing. A stalled consumer holds one image while a newer pending image replaces its predecessor. Releasing the current image is the engine's responsibility. Closing the control stream ends every frame stream of its session.

### Repack payload

[Payload additions](payload.json) are a fragment for the [development repacker](../../Image/remix/README.md). Append each array to the matching array in its payload.json when preparing a VDM development image. Keep the original apps, display overlay, input associations and base policy. The fragment installs the second privapp XML, a signed static framework overlay and the [render-node rules](sepolicy/private/player_guest_vdm.te). The repacker's stock APK step builds only the base manifest and vsock library. Install the VDM update from Gate 2 on top. The repacker cannot inject the second JNI library into an APK through a loose-file entry.

For an AOSP product, add this directory's `overlay` to PRODUCT_PACKAGE_OVERLAYS and `sepolicy/private` to SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS to include the same optional changes. Verify effective values and AVCs after boot. The base player domain already finds companion_device_service, virtual_device_service, display_service and input_service through app_api_service. The virtual device sets the IME through system_server. No additional window_service grant is needed.

Cuttlefish labels /dev/dri and renderD128 with gpu_device and gives the render node mode 0666. The policy fragment permits directory search and read/write open with ioctl for PRIME import and resource lookup. These permissions are already inherited on the tag through appdomain, technical_debt.cil and gpu_sphal_domain.te. The explicit subset documents the dependency for repacks. It does not grant access to the card node, change enforcing mode or exempt ioctl restrictions.

## Pinned source checks

All paths below use the tag `refs/tags/android-17.0.0_r2`.

- [Framework](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/) files include core/res/AndroidManifest.xml, core/res/res/values/config.xml and services/core/java/com/android/server/{SystemConfig.java,display/DisplayManagerService.java,display/VirtualDisplayAdapter.java,wm/ActivityStarter.java,pm/InstallPackageHelper.java,pm/PackageManagerShellCommand.java}. PermissionPolicy.kt under services/permission exempts updated system apps from the privapp allowlist check when no explicit entry exists. The development update still needs the platform signer. In am/ProcessList.java a package update skips persistent processes, so the old service keeps running until it is stopped or the guest reboots. power/PowerManagerService.java decides the screen-off broadcast described above.
- [Companion service](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/companion/java/com/android/server/companion/) files include CompanionDeviceShellCommand, association/AssociationRequestsProcessor, utils/PackageUtils, virtual/VirtualDeviceManagerService, VirtualDeviceImpl and GenericWindowPolicyController. Check packages/CompanionDeviceManager's CompanionAssociationActivity for the UI. The cmd_options flag occurs only in trunk_staging in [build/release](https://android.googlesource.com/platform/build/release/+/refs/tags/android-17.0.0_r2/aconfig/).
- [Role definitions](https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-17.0.0_r2/PermissionController/res/xml/roles.xml) and role-controller behaviors v33/CompanionDeviceAppStreamingRoleBehavior and v34/CompanionDeviceNearbyDeviceStreamingRoleBehavior distinguish the two system-only roles.
- [Cuttlefish](https://android.googlesource.com/device/google/cuttlefish/+/refs/tags/android-17.0.0_r2/shared/) graphics/sepolicy/file_contexts and config/ueventd.rc identify the render node. [Platform policy](https://android.googlesource.com/platform/system/sepolicy/+/refs/tags/android-17.0.0_r2/) defines gpu_device in public/device.te and service types in public/service.te.
- [NdkImageReader.cpp](https://android.googlesource.com/platform/frameworks/av/+/refs/tags/android-17.0.0_r2/media/ndk/NdkImageReader.cpp) waits for acquisition fences on the synchronous path. [gfxstream](https://android.googlesource.com/platform/hardware/google/gfxstream/+/refs/tags/android-17.0.0_r2/guest/gralloc_cb/include/gralloc_cb_bp.h) defines the validated Goldfish hostHandle. On minigbm [Mesa](https://android.googlesource.com/platform/external/mesa3d/+/refs/tags/android-17.0.0_r2/src/gfxstream/guest/) android/GrallocMinigbm.cpp and platform/drm/DrmVirtGpuDevice.cpp use the first plane FD and DRM resource info. The guest follows that path without linking vendor Mesa. If the system native-handle accessor is unavailable, the NDK socket export yields the first DMA-BUF descriptor. In [minigbm](https://android.googlesource.com/platform/external/minigbm/+/refs/tags/android-17.0.0_r2/virtgpu_virgl.c) mapping a rendered buffer asks the virtio-gpu device to transfer it from the host, so CPU frames depend on the engine's transfer path.
- In [frameworks/native](https://android.googlesource.com/platform/frameworks/native/+/refs/tags/android-17.0.0_r2/) libs/input/VirtualInputDevice.cpp registers the touchscreen's pressure axis and writes pressure only when an event carries it. services/inputflinger/reader/mapper/MultiTouchInputMapper.cpp marks a pointer as hovering when the device has that axis and the pressure is zero.
