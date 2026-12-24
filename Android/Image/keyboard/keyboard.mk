# Window removal and local input share one display settings file.
PRODUCT_COPY_FILES += \
    vendor/emulatte/Image/keyboard/display_settings.xml:$(TARGET_COPY_OUT_PRODUCT)/etc/display_settings.xml \
    vendor/emulatte/Image/keyboard/emulatte-keyboard.xml:$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/sysconfig/emulatte-keyboard.xml
