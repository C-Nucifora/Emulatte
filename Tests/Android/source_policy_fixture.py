"""Build synthetic SELinux inputs for the Android source archive tests."""

import hashlib
import struct

BINARY = "ODM/etc/selinux/precompiled_sepolicy"
CONTEXTS = "SYSTEM_EXT/etc/selinux/system_ext_seapp_contexts"
EXT = "SYSTEM_EXT/etc/selinux/system_ext_sepolicy.cil"
PARTITIONS = {"SYSTEM": "plat", "SYSTEM_EXT": "system_ext", "PRODUCT": "product"}


def compiled(domain=b"player_guest_app", permissive=False):
    # Only the v30 header, capability and permissive bitmaps and one type record.
    header = struct.pack("<II8sIIII", 0xf97cff8c, 8, b"SE Linux", 30, 1, 8, 7)
    bitmap = struct.pack("<IIIIQ", 64, 64, 1, 0, 2)
    types = struct.pack("<IIII", len(domain), 1, 1, 0) + domain
    return header + bitmap + (bitmap if permissive else struct.pack("<III", 64, 0, 0)) + types


def stamp(files):
    digests = {}
    for partition, name in PARTITIONS.items():
        root = partition + "/etc/selinux/"
        data = files[root + name + "_sepolicy.cil"] + files[root + "mapping/202604.cil"]
        digest = hashlib.sha256(data).hexdigest()
        digests[partition.lower()] = digest
        suffix = name + "_sepolicy_and_mapping.sha256"
        files[root + suffix] = files[BINARY + "." + suffix] = (digest + "\n").encode()
    return digests


def player():
    files = {
        BINARY: compiled(),
        "VENDOR/etc/selinux/plat_sepolicy_vers.txt": b"202604\n",
        "VENDOR/etc/selinux/genfs_labels_version.txt": b"202604\n",
        "VENDOR/etc/selinux/plat_pub_versioned.cil": b"(typeattribute app_202604)\n",
        "VENDOR/etc/selinux/vendor_sepolicy.cil": b"(type setup_wifi)\n",
        "ODM/etc/selinux/odm_sepolicy.cil": b"\n",
        "SYSTEM/etc/selinux/plat_sepolicy_genfs_202604.cil": b"(genfscon sysfs /class/udc ctx)\n",
        "SYSTEM/etc/selinux/plat_sepolicy.cil": b"(type su)\n; (typepermissive su)\n",
        "SYSTEM/etc/selinux/mapping/202604.cil": b"(typeattribute app_202604)\n",
        "PRODUCT/etc/selinux/product_sepolicy.cil": b"(type tombstone_transmit)\n",
        "PRODUCT/etc/selinux/mapping/202604.cil": b"\n",
        "SYSTEM_EXT/etc/selinux/mapping/202604.cil": b"\n",
        EXT: (b"(type\tplayer_guest_app )\n(allow player_guest_app self\n"
              b"  (vsock_socket (create accept listen bind read write getattr getopt setopt shutdown)))\n"),
        CONTEXTS: (b"user=_app\tname=org.local.emulatte.guest seinfo=platform isPrivApp=true "
                   b"type=privapp_data_file domain=player_guest_app levelFrom=all\n"),
    }
    stamp(files)
    return files
