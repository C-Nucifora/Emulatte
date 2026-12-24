# Player image: the android-17.0.0_r2 ARM64 Cuttlefish phone plus EmulatteGuestService.
#
# Keep the aosp_ prefix. device/google/cuttlefish/shared/device.mk looks for
# non-AOSP vendor files when a product name lacks it.
$(call inherit-product, device/google/cuttlefish/vsoc_arm64_only/phone/aosp_cf.mk)

# The player does not run nested protected VMs. Its disk has no pvmfw partition.
PRODUCT_BUILD_PVMFW_IMAGE := false

PRODUCT_NAME := aosp_player_cf_arm64
# A separate device so BoardConfig.mk can add SELinux policy.
PRODUCT_DEVICE := player_arm64

# The base product sets this only when TARGET_PRODUCT is its own name, so a
# derived product has to set it again to build the same way.
PRODUCT_SOONG_ONLY := $(RELEASE_SOONG_ONLY_CUTTLEFISH)

# The privapp allowlist and JNI library come in as dependencies.
PRODUCT_PACKAGES += EmulatteGuestService

# Let each physical scanout host tasks independently of the phone display.
PRODUCT_PACKAGE_OVERLAYS += vendor/emulatte/Image/overlay

# Keep shader cache policy in the image. No force_debuggable ramdisk overlay.
PRODUCT_SYSTEM_PROPERTIES += \
    ro.egl.blobcache.multifile=true \
    ro.egl.blobcache.multifile_limit=134217728

# Input: one touchscreen per display.
include vendor/emulatte/Image/input/input.mk
