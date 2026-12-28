"""Inspect the split SELinux policy in a cp4a user target-files ZIP.

Android hashes the CIL and mappings. The binary checks cannot establish
whether the precompiled policy came from those sources.
"""

import hashlib
import re
import struct

VERSION = "202604"
PRECOMPILED = "ODM/etc/selinux/precompiled_sepolicy"
GUEST = "SYSTEM_EXT/etc/selinux/system_ext_sepolicy.cil"
CONTEXTS = "SYSTEM_EXT/etc/selinux/system_ext_seapp_contexts"
PARTITIONS = (("SYSTEM", "plat"), ("SYSTEM_EXT", "system_ext"), ("PRODUCT", "product"))
LISTENER = set(b"create bind listen accept read write getattr getopt setopt shutdown".split())


def check_binary(data, blockers):
    # libsepol/src/write.c at f43d51bd. policydb_write emits the v30 header,
    # then ebitmap_write stores capabilities followed by permissive types.
    if len(data) < 44 or not data.startswith(struct.pack("<II8sI", 0xf97cff8c, 8, b"SE Linux", 30)):
        blockers.append(f"{PRECOMPILED} lacks the SELinux v30 policy header")
        return
    width, high, nodes = struct.unpack_from("<III", data, 32)
    offset = 44 + 12 * nodes  # Each node has a 32-bit start bit and 64 bits of data.
    if (width != 64 or high % 64 or bool(high) != bool(nodes)
            or nodes > high // 64 or offset + 12 > len(data)):
        blockers.append(f"{PRECOMPILED} has an invalid capability bitmap")
        return
    if struct.unpack_from("<III", data, offset) != (64, 0, 0):
        blockers.append(f"{PRECOMPILED} needs an empty permissive domain bitmap")

    # type_write stores length, ID, properties and bounds before the name.
    # app_domain also declares types such as player_guest_app_userfaultfd.
    domain = b"player_guest_app"
    for match in re.finditer(domain, data):
        start = match.start() - 16
        if start >= offset + 12 and struct.unpack_from("<I4xI", data, start) == (len(domain), 1):
            return
    blockers.append(f"{PRECOMPILED} lacks the player_guest_app type")


def check_cil(path, data, blockers):
    # Ignore CIL comments, line markers and quoted strings when looking for rules.
    rules = re.sub(rb';[^\r\n]*|"[^"\r\n]*"', b" ", data)
    if match := re.search(rb"\(\s*typepermissive\s+([^\s()]+)", rules):
        blockers.append(f"{path} makes {match[1].decode(errors='replace')} permissive")
    sockets = re.findall(rb"\(\s*allow\s+player_guest_app\s+self\s*\(\s*vsock_socket\s*\(([^()]*)\)", rules)
    permissions = {word for group in sockets for word in group.split()}
    if b"connect" in permissions:
        blockers.append(f"{path} lets player_guest_app connect over vsock")
    if re.search(rb"\(\s*allow\s+player_guest_app\s+gpu_device\s*\(", rules):
        blockers.append(f"{path} contains the lab-only vdm rule for player_guest_app and gpu_device")
    if path == GUEST:
        if not re.search(rb"\(\s*type\s+player_guest_app\s*\)", rules):
            blockers.append(f"{path} does not declare player_guest_app")
        if missing := LISTENER - permissions:
            names = b" ".join(sorted(missing)).decode()
            blockers.append(f"{path} lacks player_guest_app vsock_socket permissions: {names}")


def maps_guest(contexts):
    # Match the selectors in GuestService/sepolicy/private/seapp_contexts.
    package = b"name=org.local.emulatte.guest"
    wanted = {b"user=_app", b"seinfo=platform", b"isPrivApp=true", package,
              b"domain=player_guest_app", b"type=privapp_data_file", b"levelFrom=all"}
    matches = []
    for line in contexts.splitlines():
        fields = line.partition(b"#")[0].split()
        if package in fields or b"domain=player_guest_app" in fields:
            matches.append(sorted(fields))
    return matches == [sorted(wanted)]


def inspect(archive, files, blockers):
    """Read only regular, nonempty members selected by source_target.members."""
    def read(path):
        if path not in files:
            blockers.append(f"missing, empty or non-regular input: {path}")
            return None
        data = archive.read(path)
        if path.endswith(".cil"):
            check_cil(path, data, blockers)
        return data

    def version(name):
        path = "VENDOR/etc/selinux/" + name
        data = read(path)
        if data is None:
            return None
        value = data.removesuffix(b"\n").decode("ascii", errors="replace")
        if value != VERSION:
            blockers.append(f"{path} needs {VERSION}, found {value!r}")
        return value

    mapping = version("plat_sepolicy_vers.txt")
    genfs = version("genfs_labels_version.txt")
    binary = read(PRECOMPILED)
    if binary is not None:
        check_binary(binary, blockers)
    contexts = read(CONTEXTS)
    if contexts is not None and not maps_guest(contexts):
        blockers.append(f"{CONTEXTS} needs one mapping of org.local.emulatte.guest to player_guest_app")

    # The other split inputs in init/selinux.cpp are outside the three digests.
    for path in ("VENDOR/etc/selinux/plat_pub_versioned.cil", "VENDOR/etc/selinux/vendor_sepolicy.cil",
                 "ODM/etc/selinux/odm_sepolicy.cil", f"SYSTEM/etc/selinux/plat_sepolicy_genfs_{VERSION}.cil"):
        read(path)
    optional = {f"{part}/etc/selinux/mapping/{VERSION}.compat.cil" for part in ("SYSTEM", "SYSTEM_EXT")}
    for path in sorted(optional.intersection(archive.namelist())):
        read(path)

    # system/sepolicy/Android.bp at 7e7e42e3 hashes the two files in this order.
    # A filtered mapping can be just a newline. It still contributes to the hash.
    digests = {}
    for partition, name in PARTITIONS:
        root = f"{partition}/etc/selinux"
        policy = f"{root}/{name}_sepolicy.cil"
        mapping_file = f"{root}/mapping/{VERSION}.cil"
        cil, rules = read(policy), read(mapping_file)
        expected = None
        if cil is not None and rules is not None:
            expected = hashlib.sha256(cil + rules).hexdigest()
            digests[partition.lower()] = expected
        suffix = f"{name}_sepolicy_and_mapping.sha256"
        for copy in (f"{root}/{suffix}", f"{PRECOMPILED}.{suffix}"):
            data = read(copy)
            if data is not None and expected is not None and data.removesuffix(b"\n") != expected.encode():
                blockers.append(f"{copy} does not match the SHA-256 of {policy} and {mapping_file}")
    return dict(mappingVersion=mapping, genfsLabelsVersion=genfs, cilAndMappingSha256=digests,
                precompiledSha256=hashlib.sha256(binary).hexdigest() if binary is not None else None)
