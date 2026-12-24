"""Translate checkout policy and compile the same inputs as Android init."""

import hashlib
import re
import subprocess
from pathlib import Path

APP_DOMAIN = Path(__file__).with_name("app_domain.cil")
ID = r"([A-Za-z_][A-Za-z0-9_]*)"


def translate(text):
    """Translate the player's TE subset. Never drop an unknown rule."""
    text = re.sub(r"#.*", "", text)
    text = re.sub(r"app_domain\s*\(\s*" + ID + r"\s*\)", r"app_domain(\1);", text)
    output = []
    statements = text.split(";")
    if statements.pop().strip():
        raise ValueError("unterminated TE statement")
    for statement in statements:
        rule = " ".join(statement.split())
        if not rule:
            continue
        if match := re.fullmatch(r"type " + ID + r" *, *" + ID, rule):
            name, attribute = match.groups()
            output.extend([f"(type {name})", f"(roletype object_r {name})",
                           f"(typeattributeset {attribute} ({name}))"])
        elif match := re.fullmatch(r"typeattribute " + ID + " " + ID, rule):
            name, attribute = match.groups()
            output.append(f"(typeattributeset {attribute} ({name}))")
        elif match := re.fullmatch(r"app_domain\(" + ID + r"\)", rule):
            output.append(APP_DOMAIN.read_text().format(domain=match[1]).rstrip())
        elif match := re.fullmatch("allow " + ID + " " + ID + ":" + ID +
                                   r" (\{[A-Za-z0-9_ ]+\}|[A-Za-z0-9_]+)", rule):
            name, target, kind, permissions = match.groups()
            output.append(f"(allow {name} {target} ({kind} ({permissions.strip('{} ')})))")
        elif match := re.fullmatch("allowxperm " + ID + r" self:netlink_route_socket nlmsg "
                                   r"\{ (0x[0-9a-f]+(?: 0x[0-9a-f]+)*) \}", rule):
            output.append(f"(allowx {match[1]} self (nlmsg netlink_route_socket ({match[2]})))")
        else:
            raise ValueError(f"unsupported TE rule: {rule}")
    return "\n".join(output) + "\n"


def merge_policy(cil, contexts, paths):
    for path in paths:
        text = path.read_text()
        if path.name == "seapp_contexts":
            contexts = contexts.rstrip("\n") + "\n" + text.rstrip("\n") + "\n"
        else:
            if path.suffix == ".te":
                text = translate(text)
            elif path.suffix != ".cil":
                raise ValueError(f"unknown policy file: {path}")
            cil = cil.rstrip("\n") + "\n" + text.rstrip("\n") + "\n"
    return cil, contexts


def policy_digest(directory, version):
    h = hashlib.sha256((directory / "system_ext_sepolicy.cil").read_bytes())
    h.update((directory / "mapping" / f"{version}.cil").read_bytes())
    return h.hexdigest() + "\n"


def compile_policy(fs, paths=None):
    plat, ext, prod, vendor, odm = [fs / name / "etc/selinux" for name in
                                   ("system/system", "system_ext", "product", "vendor", "odm")]
    version = (vendor / "plat_sepolicy_vers.txt").read_text().strip()
    genfs = (vendor / "genfs_labels_version.txt").read_text().strip()
    if (version, genfs) != ("202604", "202604"):
        raise ValueError(f"review app_domain and init inputs for mappings {version}, {genfs}")
    cil = ext / "system_ext_sepolicy.cil"
    contexts = ext / "system_ext_seapp_contexts"
    digest = ext / "system_ext_sepolicy_and_mapping.sha256"
    if paths is not None:
        rules, mappings = merge_policy(cil.read_text(), contexts.read_text(), paths)
        cil.write_text(rules)
        contexts.write_text(mappings)
        digest.write_text(policy_digest(ext, version))

    # A stale ODM digest makes init compile the split policy at boot.
    stock = odm / ("precompiled_sepolicy." + digest.name)
    if digest.read_text() != policy_digest(ext, version) or digest.read_text() == stock.read_text():
        raise ValueError("invalid or unchanged system_ext policy digest")
    inputs = []
    for directory, name in ((plat, "plat"), (ext, "system_ext"), (prod, "product")):
        inputs.extend([directory / f"{name}_sepolicy.cil", directory / f"mapping/{version}.cil"])
        compat = directory / f"mapping/{version}.compat.cil"
        if directory != prod and compat.exists():
            inputs.append(compat)
    inputs.extend([vendor / "plat_pub_versioned.cil", vendor / "vendor_sepolicy.cil",
                   odm / "odm_sepolicy.cil", plat / f"plat_sepolicy_genfs_{genfs}.cil"])
    subprocess.run(["secilc", "-m", "-M", "true", "-G", "-c", "30", "-o", "policy",
                    "-f", "/dev/null", *inputs], check=True)
    if b"player_guest_app" not in Path("policy").read_bytes():
        raise ValueError("compiled policy lacks player_guest_app")
