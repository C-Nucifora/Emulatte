include device/google/cuttlefish/vsoc_arm64_only/BoardConfig.mk

# PlayerGuestService cannot open its vsock listener without this domain.
SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS += vendor/androidplayer/GuestService/sepolicy/private
