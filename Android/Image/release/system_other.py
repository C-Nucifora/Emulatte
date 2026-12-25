"""Make Android check system_other when it reads it, or leave the partition out.

system_other is slot B's system. It holds compiled app code that Android copies
to the data disk on its first boot. No other vbmeta names it, and AOSP's fstab
mounts it without dm-verity. The partition does carry a signed hash tree, and the
signer puts our key into the verified product partition. The fstab only has to
name that key. libfs_avb then checks the struct and dm-verity checks every block
(fs_mgr.cpp:1641 and fs_avb.cpp:539 at 82b935c4).
"""

import re
import shutil

import payload

FSTAB = "SYSTEM/etc/fstab.postinstall"
KEY = "PRODUCT/etc/security/avb/system_other.avbpubkey"
STOCK = "system /postinstall erofs ro,nosuid,nodev,noexec slotselect_other,logical"
CHECKED = f"{STOCK},avb_keys=/product/etc/security/avb/system_other.avbpubkey"
# system_server asks for the copy if this is 1 (DexOptHelper.java:141).
COPY = "ro.cp_system_other_odex"
SETTING = re.compile(r"(building_|avb_)?system_other_")


def entries(text):
    return [" ".join(line.split()) for line in text.splitlines() if line.strip() and not line.startswith("#")]


def require_check(tree):
    """Leave one line, the one with the key. fs_mgr goes on to the next line when a check fails."""
    path = tree / FSTAB
    if STOCK not in entries(path.read_text()) or not (tree / KEY).is_file():
        raise ValueError("system_other is no longer mounted or signed as expected")
    path.write_text(f"# Only this line. Without the key Android would mount changed contents.\n{CHECKED}\n")


def leave_out(tree, property_files):
    """Drop the partition's contents, its settings and the request to copy it. Call it after set_misc_info."""
    shutil.rmtree(tree / "SYSTEM_OTHER")
    for name in (FSTAB, KEY, "META/system_other_filesystem_config.txt"):
        (tree / name).unlink()
    path = tree / "META/misc_info.txt"
    path.write_text("".join(line for line in path.read_text().splitlines(keepends=True) if not SETTING.match(line)))
    for path in property_files:
        path.write_text(payload.properties(path.read_text(), {COPY: None}))


def verify(fs, key, present):
    """Check the unpacked image. key holds the bytes of our public key."""
    fstab, shipped = fs / "system/system/etc/fstab.postinstall", fs / "product/etc/security/avb/system_other.avbpubkey"
    if not present:
        if fstab.exists() or shipped.exists():
            raise ValueError("the image still expects a system_other")
        return
    if entries(fstab.read_text()) != [CHECKED] or shipped.read_bytes() != key:
        raise ValueError("Android would mount system_other without checking it against our key")
