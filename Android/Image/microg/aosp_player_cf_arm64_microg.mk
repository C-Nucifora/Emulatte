$(call inherit-product, vendor/emulatte/Image/aosp_player_cf_arm64.mk)

PRODUCT_NAME := aosp_player_cf_arm64_microg

PRODUCT_PACKAGES += \
    EmulatteGmsCore \
    EmulatteMicroGCompanion \
    EmulatteGmsCoreLibraries \
    EmulatteGmsCoreLibraryPath

PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/microg/privapp-permissions-microg.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/permissions/privapp-permissions-microg.xml \
    vendor/emulatte/Image/microg/default-permissions-microg.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/default-permissions/default-permissions-microg.xml \
    vendor/emulatte/Image/microg/sysconfig-microg.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/sysconfig/microg.xml
