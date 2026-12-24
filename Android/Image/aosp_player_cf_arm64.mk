# Player image: the android-17.0.0_r2 ARM64 Cuttlefish phone plus PlayerGuestService.
#
# Keep the aosp_ prefix. device/google/cuttlefish/shared/device.mk looks for
# non-AOSP vendor files when a product name lacks it.
$(call inherit-product, device/google/cuttlefish/vsoc_arm64_only/phone/aosp_cf.mk)

PRODUCT_NAME := aosp_player_cf_arm64
# A separate device so BoardConfig.mk can add SELinux policy.
PRODUCT_DEVICE := player_arm64

# The base product sets this only when TARGET_PRODUCT is its own name, so a
# derived product has to set it again to build the same way.
PRODUCT_SOONG_ONLY := $(RELEASE_SOONG_ONLY_CUTTLEFISH)

# The privapp allowlist and JNI library come in as dependencies.
PRODUCT_PACKAGES += PlayerGuestService
