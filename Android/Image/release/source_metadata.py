"""Read Soong properties and signing registrations from target files."""

import re

import compare

PRODUCT_PROPS = "PRODUCT/etc/build.prop"
MISC = "META/misc_info.txt"
APK = "META/apkcerts.txt"
APEX = "META/apexkeys.txt"


def assignments(archive, name):
    # Soong concatenates five partitions into recovery's prop.default. Check every copy.
    seen = {}
    for line in archive.read(name).decode().splitlines():
        for key, value in compare.parse_props(line.strip()).items():
            # AOSP repeats identical vendor properties. The signer needs unique misc_info keys.
            if key in seen and (name == MISC or name.endswith("/build.prop") and seen[key] != value):
                raise ValueError(f"{name} repeats {key}")
            seen[key] = value
            yield key, value


def registrations(archive, path, installed):
    # Soong's apkcerts.txt also lists modules that are not in this product.
    # ReadApkCerts and ReadApexKeysInfo require these columns in this order.
    columns = (("name", "certificate", "private_key") if path == APK else
               ("name", "public_key", "private_key", "container_certificate", "container_private_key"))
    rows = {}
    for i, line in enumerate(archive.read(path).decode().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = re.findall(r'(\w+)="([^"]*)"', line)
        row = dict(fields)
        if row.get("name") and row["name"] not in installed:
            continue
        if (not row.get("name") or len(row) != len(fields) or tuple(row)[:len(columns)] != columns
                or not re.fullmatch(r'\w+="[^"]*"(?:\s+\w+="[^"]*")*', line.strip())):
            raise ValueError(f"malformed registration in {path} line {i}")
        name = row["name"]
        if name in rows:
            raise ValueError(f"duplicate registration for {name} in {path}")
        rows[name] = row
    return rows
