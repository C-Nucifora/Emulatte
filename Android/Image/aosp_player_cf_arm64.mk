# Player image: the android-17.0.0_r2 ARM64 Cuttlefish phone plus EmulatteGuestService.
#
# Keep the aosp_ prefix. device/google/cuttlefish/shared/device.mk looks for
# non-AOSP vendor files when a product name lacks it.

# The engine has no Bluetooth, UWB or Thread controller. Cuttlefish's makefiles
# read these when they are inherited below. The first leaves out the Bluetooth
# HAL. cuttlefish.patch keeps the feature, which Android's own Settings needs.
BOARD_HAVE_BLUETOOTH := false
CF_VENDOR_NO_UWB := true
CF_VENDOR_NO_THREADNETWORK := true

# Cuttlefish's audio HAL has no real MMAP or compressed offload output. Replace
# the two audio blocks in device/google/cuttlefish/shared/device.mk, which it
# skips when these variables are set. Compare them when the pinned commit moves.
$(call soong_config_set, audio_hal, fcm_version, SYSTEM)
LOCAL_AUDIO_PRODUCT_PACKAGE := \
    android.hardware.audio.parameter_parser.example_service \
    com.android.hardware.audio
PRODUCT_SYSTEM_EXT_PROPERTIES += \
    ro.audio.ihaladaptervendorextension_enabled=true
# 1 is AAUDIO_POLICY_NEVER. Only audio HALs older than AIDL read these. The AIDL
# HAL reports the same policy because the file below has no MMAP ports.
PRODUCT_PRODUCT_PROPERTIES += \
    aaudio.mmap_policy=1 \
    aaudio.mmap_exclusive_policy=1

LOCAL_AUDIO_PRODUCT_COPY_FILES := \
    device/google/cuttlefish/shared/config/audio/policy/audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/audio_policy_configuration.xml \
    device/google/cuttlefish/shared/config/audio/policy/bluetooth_with_le_audio_policy_configuration_7_0.xml:$(TARGET_COPY_OUT_VENDOR)/etc/bluetooth_with_le_audio_policy_configuration_7_0.xml \
    vendor/emulatte/Image/audio/primary_audio_policy_configuration.xml:$(TARGET_COPY_OUT_VENDOR)/etc/primary_audio_policy_configuration.xml
$(call inherit-product, hardware/interfaces/audio/aidl/default/audio_effects.mk)

$(call inherit-product, device/google/cuttlefish/vsoc_arm64_only/phone/aosp_cf.mk)

# Replace the optional 2 GiB phone defaults with phone-xhdpi-4096-dalvik-heap.mk.
# init selects the 6144 profile for larger instances before Zygote starts.
PRODUCT_VENDOR_PROPERTIES += \
    dalvik.vm.heapstartsize=8m \
    dalvik.vm.heapgrowthlimit=192m \
    dalvik.vm.heapsize=512m \
    dalvik.vm.heaptargetutilization=0.6 \
    dalvik.vm.heapminfree=8m \
    dalvik.vm.heapmaxfree=16m
PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/init/init.emulatte-heap.rc:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/init/init.emulatte-heap.rc

# Cuttlefish has no switch for its NFC HAL. This tells apexd to skip it.
PRODUCT_VENDOR_PROPERTIES += ro.boot.vendor.apex.com.android.hardware.nfc=none

# Stop Android from starting services for hardware the engine lacks.
PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/permissions/emulatte-absent-hardware.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/permissions/emulatte-absent-hardware.xml

# Without these Settings offers LE audio sharing while Bluetooth is off.
# Cuttlefish sets both to true on vendor. init reads product last.
PRODUCT_PRODUCT_PROPERTIES += \
    bluetooth.profile.bap.broadcast.assist.enabled=false \
    bluetooth.profile.bap.broadcast.source.enabled=false

# Product loads after both stock 60 Hz votes in system and vendor.
# Zero clears the fallback. A missing property would default to 60 again.
PRODUCT_PRODUCT_PROPERTIES += ro.surface_flinger.game_default_frame_rate_override=0

# With this on, each display connection sends one rate event per display to every
# listener. From about seven displays that can crowd out system_server's hotplug.
PRODUCT_PRODUCT_PROPERTIES += ro.surface_flinger.enable_frame_rate_override=false

# Report boot progress, load the balloon driver, set up OBB access and remove the A+B shortcut.
PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/init/init.emulatte-milestones.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/init.emulatte-milestones.rc \
    vendor/emulatte/Image/init/init.emulatte.rc:$(TARGET_COPY_OUT_VENDOR)/etc/init/init.emulatte.rc \
    vendor/emulatte/Image/init/obb-access.sh:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/emulatte/obb-access.sh

# Only the virtio-media provider selected by --cameras reads this file.
PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/camera/external_camera_config.xml:$(TARGET_COPY_OUT_VENDOR)/etc/external_camera_config.xml

# The player does not run nested protected VMs. Its disk has no pvmfw partition.
PRODUCT_BUILD_PVMFW_IMAGE := false

PRODUCT_NAME := aosp_player_cf_arm64
# A separate device so BoardConfig.mk can add SELinux policy.
PRODUCT_DEVICE := player_arm64

# The base product sets this only when TARGET_PRODUCT is its own name, so a
# derived product has to set it again to build the same way.
PRODUCT_SOONG_ONLY := $(RELEASE_SOONG_ONLY_CUTTLEFISH)

# The privapp allowlist and JNI library come in as dependencies.
PRODUCT_PACKAGES += EmulatteGuestService EmulatteLogReader

# Let each physical scanout host tasks independently of the phone display. Start
# with Bluetooth off and without its Quick Settings tile.
PRODUCT_PACKAGE_OVERLAYS += vendor/emulatte/Image/overlay

ifeq ($(EMULATTE_VDM),true)
$(call soong_config_set,emulatte,vdm,true)
PRODUCT_PACKAGE_OVERLAYS += vendor/emulatte/GuestService/vdm/overlay
endif

# A separate APK, so it can also be added to a prebuilt image.
PRODUCT_PACKAGES += EmulatteFrameworkOverlay

# Set ro.emulatte.composer_sha256 to the hash of the composer APEX this build installs.
PRODUCT_PACKAGES += emulatte-composer.rc

# The generic system product restricts properties from derived products.
PRODUCT_SYSTEM_EXT_PROPERTIES += \
    ro.egl.blobcache.multifile=true \
    ro.egl.blobcache.multifile_limit=134217728

# Let SurfaceFlinger skip idle displays when another app draws a frame.
PRODUCT_SYSTEM_EXT_PROPERTIES += debug.sf.isolate_display_refresh=true

# Input: one touchscreen per display.
include vendor/emulatte/Image/input/input.mk

# Typing: Emulatte Keyboard is the input method on every display.
include vendor/emulatte/Image/keyboard/keyboard.mk
