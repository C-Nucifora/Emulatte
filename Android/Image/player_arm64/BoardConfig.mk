include device/google/cuttlefish/vsoc_arm64_only/BoardConfig.mk

# At this point product inheritance has been resolved. An unpatched
# Cuttlefish user build otherwise boots with unauthenticated ADB enabled.
ifneq ($(filter set_adb,$(PRODUCT_PACKAGES)),)
$(error Remove set_adb from this product by applying Android/Image/cuttlefish.patch)
endif
ifneq ($(filter ro.adb.secure=0 persist.adb.tcp.port=5555 service.adb.listen_addrs=%,$(subst ?=,=,$(PRODUCT_PRODUCT_PROPERTIES) $(PRODUCT_SYSTEM_PROPERTIES))),)
$(error The player image must not enable development ADB defaults)
endif

# EmulatteGuestService cannot open its vsock listener without this domain.
SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS += vendor/emulatte/GuestService/sepolicy/private

# Cuttlefish defines setup_wifi in vendor policy.
BOARD_VENDOR_SEPOLICY_DIRS += vendor/emulatte/Image/sepolicy/vendor
