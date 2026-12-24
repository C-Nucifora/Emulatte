$(call inherit-product, vendor/emulatte/Image/aosp_player_cf_arm64.mk)

PRODUCT_NAME := aosp_player_cf_arm64_microg

PRODUCT_PACKAGES += \
    EmulatteGmsCore \
    EmulatteMicroGCompanion \
    EmulatteGmsCoreLibraries \
    EmulatteGmsCoreLibraryPath

# The framework patch reports Google's certificate only when this is set.
PRODUCT_SYSTEM_EXT_PROPERTIES += ro.emulatte.microg=true

# BoardConfig.mk reads ro.emulatte.features from this folder. It adds the word microg.
PLAYER_FEATURES := microg

PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/microg/privapp-permissions-microg.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/permissions/privapp-permissions-microg.xml \
    vendor/emulatte/Image/microg/default-permissions-microg.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/default-permissions/default-permissions-microg.xml \
    vendor/emulatte/Image/microg/sysconfig-microg.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/sysconfig/microg.xml
