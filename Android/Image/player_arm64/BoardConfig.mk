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

ifeq ($(EMULATTE_VDM),true)
SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS += vendor/emulatte/GuestService/vdm/sepolicy/private
endif

# Cuttlefish defines setup_wifi in vendor policy.
BOARD_VENDOR_SEPOLICY_DIRS += vendor/emulatte/Image/sepolicy/vendor

# PRODUCT_SYSTEM_EXT_PROPERTIES splits values at spaces. Keep the whole line in a prop file.
# A derived product can name its own folder for the two files in PLAYER_FEATURES.
ifneq ($(shell grep -E '^[[:space:]]*exec_background .* -- /system/bin/modprobe -d /system/lib/modules virtio_balloon[.]ko[[:space:]]*$$' vendor/emulatte/Image/init/init.emulatte.rc),)
TARGET_SYSTEM_EXT_PROP += vendor/emulatte/Image/$(or $(PLAYER_FEATURES),player_arm64)/$(if $(filter true,$(EMULATTE_VDM)),vdm-)features-balloon.prop
else
TARGET_SYSTEM_EXT_PROP += vendor/emulatte/Image/$(or $(PLAYER_FEATURES),player_arm64)/$(if $(filter true,$(EMULATTE_VDM)),vdm-)features.prop
endif
