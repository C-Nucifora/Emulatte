"""Read the finished images back and look for anything a release must not carry."""

import base64
import hashlib
import json
import os
import re
from pathlib import Path
from subprocess import DEVNULL, check_output, run
from xml.etree import ElementTree as ET
from zipfile import ZipFile

import engine
import images
import packages
import services
import system_other
import target

# Published key material that signing cannot reach. None of it can sign for this image.
KNOWN = {
    # WebView binds Samsung's stylus service if Samsung or the AOSP platform test key signed it.
    ("product/app/webview/webview.apk", "platform"),
    # Files for nested VMs, which the engine turns off. The outer APEX carries our keys.
    ("system/system/apex/com.android.virt.apex", "testkey_rsa4096"),
    ("system/system/apex/com.android.virt.apex", "com.android.runtime"),
}


def pem_modulus(path, kind):
    """The RSA modulus of a public certificate or a published test key."""
    # otatools holds a test key with a passphrase. Skip it. Never wait for a prompt.
    command = ["openssl", kind, "-noout", "-modulus", "-in", path]
    if kind == "rsa":
        command += ["-passin", "pass:"]
    out = run(command, stdin=DEVNULL, capture_output=True, text=True).stdout
    match = re.search("Modulus=([0-9A-F]+)", out)
    return bytes.fromhex(match[1]) if match else None


def window(data, size=24):
    """A piece grep can take as one line of a pattern file."""
    for start in range(8, len(data) - size):
        piece = data[start:start + size]
        if b"\n" not in piece and b"\0" not in piece:
            return piece
    raise ValueError("no usable search window")


def needles(moduli, certificates):
    """Map each search pattern to a key name. moduli and certificates are {name: bytes}."""
    found = {}
    for name, value in moduli.items():
        found[window(value)] = name
        found[value[8:40].hex().encode()] = name
        for shift in range(3):
            found[base64.b64encode(bytes(shift) + value[8:44])[4:-4]] = name
    for name, der in certificates.items():
        sha = hashlib.sha256(der).digest()
        found[sha.hex().encode()] = name
        found[sha.hex(":").upper().encode()] = name
        if b"\n" not in sha and b"\0" not in sha:
            found[sha] = name
    return found


def published(ota, stock):
    """Collect test keys from otatools and from the packages of the stock image."""
    moduli, certificates = {}, {}
    for path in sorted(ota.rglob("*.pem")):
        parts = path.relative_to(ota).parts
        if parts[0] not in ("build", "device", "external", "packages") or "tests" in parts:
            continue
        name = path.name.removesuffix(".pem").removesuffix(".x509")
        value = pem_modulus(path, "x509" if path.name.endswith(".x509.pem") else "rsa")
        if value:
            moduli.setdefault(name + (" certificate" if path.name.endswith(".x509.pem") else " key"), value)
        if path.name.endswith(".x509.pem"):
            certificates[name + " certificate"] = der(path)
    for path in sorted(stock.rglob("*.apex")):
        with ZipFile(path) as z:
            key = z.read("apex_pubkey")
        moduli.setdefault(path.stem + " payload key", key[8:8 + int.from_bytes(key[:4], "big") // 8])
    return needles(moduli, certificates)


def der(path):
    text = Path(path).read_text()
    return base64.b64decode(re.search("BEGIN CERTIFICATE-----(.*?)-----END", text, re.S)[1])


def search(patterns, tree):
    """Return {(file, key name)} for every published key in the tree."""
    listing = Path("needles").absolute()
    listing.write_bytes(b"\n".join(patterns) + b"\n")
    # -a reads binaries as text and -o prints the match, which names the key.
    out = run(["grep", "-raoF", "--null", "-f", listing, "."], cwd=tree, capture_output=True,
              env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"})
    if out.returncode not in (0, 1):
        raise ValueError("grep failed while searching for test keys")
    hits = set()
    for line in out.stdout.split(b"\n"):
        path, sep, match = line.partition(b"\0")
        if sep:
            hits.add((path.decode().removeprefix("./"), patterns[match]))
    return hits


def unexpected(hits, known=KNOWN):
    """Drop only the listed leftovers. A file inside an APEX counts as that APEX."""
    return sorted((path, name) for path, name in hits
                  if not any((path == file or path.startswith(file + "!")) and name.split()[0] == key
                             for file, key in known))


def signers(fs, keys):
    """Check that every APK, APEX and nested APK carries one of our keys."""
    ours = {hashlib.sha256(der(p)).hexdigest(): p.name for p in keys.glob("*.x509.pem")}
    public = {}
    for path in sorted(keys.glob("*.pem")):
        if not path.name.endswith(".x509.pem"):
            images.call("avbtool", "extract_public_key", "--key", path, "--output", "key.avbpubkey")
            public[Path("key.avbpubkey").read_bytes()] = path.name
    payloads = Path("audit/apex")
    result, names, plan = {}, {}, {}
    for path in sorted(p for p in fs.rglob("*") if p.suffix in (".apk", ".apex") and p.is_file()):
        if path.is_symlink():
            continue
        rel = str(path.relative_to(fs))
        members = [(rel, path)]
        if path.suffix == ".apex":
            out = payloads / (rel + "!")
            out.parent.mkdir(parents=True, exist_ok=True)
            images.call("deapexer", "--debugfs_path", "ota/bin/debugfs_static",
                        "--fsckerofs_path", "ota/bin/fsck.erofs", "extract", path, out)
            with ZipFile(path) as z:
                key = z.read("apex_pubkey")
            if key not in public:
                raise ValueError(f"{rel} has a payload key that is not ours")
            result[rel + "!payload"] = public[key]
            names[path.name] = json.loads(check_output(["deapexer", "info", path], text=True))["name"]
            plan[path.name] = (None, key)
            members += [(f"{rel}!{p.relative_to(out)}", p) for p in sorted(out.rglob("*.apk"))]
        for label, file in members:
            if file.suffix == ".apk":
                package = check_output(["aapt2", "dump", "packagename", file], text=True).strip()
                if package == "org.local.emulatte.lab":
                    raise ValueError(f"{label} contains the standalone lab fixture")
            signer = packages.certificate(file)
            if signer not in ours:
                raise ValueError(f"{label} is signed by {signer}, which is not ours")
            result[label] = ours[signer]
    target.same_name_same_key(plan, names)
    return result


def payload_files(directory):
    """Every file and link below an unpacked APEX payload."""
    return {str(p.relative_to(directory)): os.readlink(p) if p.is_symlink() else p.read_bytes()
            for p in sorted(directory.rglob("*")) if p.is_symlink() or p.is_file()}


def verify_avb(key, other):
    """Check hashes, signatures and chains of the images as they will ship."""
    images.call("avbtool", "extract_public_key", "--key", key, "--output", "release.avbpubkey")
    folder = Path("audit/avb")
    folder.mkdir()
    for path in Path("audit/lp").glob("*_a.img"):
        (folder / path.name.replace("_a.img", ".img")).symlink_to(path.absolute())
    for path in Path("result").glob("*.img"):
        (folder / path.name).symlink_to(path.absolute())
    chains = []
    for name, slot in images.CHAINS.items():
        chains += ["--expected_chain_partition", f"{name}:{slot}:release.avbpubkey"]
    images.call("avbtool", "verify_image", "--image", folder / "vbmeta.img", "--key", key,
                "--follow_chain_partitions", *chains)
    if not other:
        return hashlib.sha256(Path("release.avbpubkey").read_bytes()).hexdigest()
    # Slot B holds compiled app code and is outside the chain.
    (folder / "system_other.img").symlink_to(Path("audit/lp/system_b.img").absolute())
    images.call("avbtool", "verify_image", "--image", folder / "system_other.img", "--key", key)
    images.call("fsck.erofs", "--extract=audit/other", "audit/lp/system_b.img")
    return hashlib.sha256(Path("release.avbpubkey").read_bytes()).hexdigest()


def check_lab_features(fs, apex, *, lab_log_stream=False):
    """Only an explicit lab build may pair the log service with its marker."""
    features = set()
    for path in target.property_files(fs):
        for line in path.read_text().splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip().rstrip("? ") == "ro.emulatte.features":
                features.update(value.split())
    if "vdm" in features:
        raise ValueError("ro.emulatte.features includes the lab-only vdm feature")

    logging = "seriallogging" in services.in_image(fs, apex)
    marked = services.LAB_LOG_STREAM in features
    if lab_log_stream:
        if not logging or not marked:
            raise ValueError("a lab log build needs both seriallogging and the lab-log-stream marker")
    elif logging:
        raise ValueError("release image contains seriallogging, which sends Android logs to the Mac")
    elif marked:
        raise ValueError("ro.emulatte.features marks this image as lab-log-stream")

    # Check installed package names, including APKs extracted from APEX payloads.
    # A renamed helper can otherwise pass the signer check after release signing.
    for tree in (fs, apex):
        for apk in tree.rglob("*.apk"):
            if apk.is_symlink() or not apk.is_file():
                continue
            package = check_output(["aapt2", "dump", "packagename", apk], text=True).strip()
            if not package:
                raise ValueError(f"missing package name in {apk}")
            if package == "org.local.emulatte.mirror":
                raise ValueError(f"lab mirror helper in release image: {apk}")
            if package == "org.local.emulatte.transitions":
                raise ValueError(f"lab transition fixture in release image: {apk}")

    apk = fs / "system_ext/priv-app" / packages.GUEST / f"{packages.GUEST}.apk"
    with ZipFile(apk) as guest:
        for entry in guest.infolist():
            if entry.filename.endswith(".dex") and b"Lorg/local/emulatte/guest/SwipeLock;" in guest.read(entry):
                raise ValueError(f"{apk} contains the lab-only SwipeLock helper in {entry.filename}")

    check_vdm_permissions(fs, apk)


def check_vdm_permissions(fs, apk):
    """Look for the lab grants even if the image does not advertise vdm."""
    supplement = Path(__file__).resolve().parents[2] / "GuestService/vdm/AndroidManifest.xml"
    denied = {item.attrib["{http://schemas.android.com/apk/res/android}name"]
              for item in ET.parse(supplement).findall("uses-permission")}
    # Keep capture forbidden even if it moves out of the development supplement.
    denied.add("android.permission.CAPTURE_VIDEO_OUTPUT")
    report = check_output(["aapt2", "dump", "badging", apk], text=True)
    requested = set(re.findall(r"uses-permission(?:-sdk-\d+)?: name='([^']+)'", report))
    if not requested:
        raise ValueError(f"could not read the permissions of {apk}")
    if extra := requested & denied:
        raise ValueError(f"{apk} requests lab-only vdm permissions: {', '.join(sorted(extra))}")

    for path in fs.rglob("etc/permissions/*.xml"):
        if not path.is_file():
            continue
        data = path.read_bytes()
        if b"privapp-permissions" not in data:
            continue
        try:
            root = ET.fromstring(data)
        except ET.ParseError as error:
            raise ValueError(f"cannot check permissions in {path}: {error}") from error
        for item in root.findall("privapp-permissions[@package='org.local.emulatte.guest']/permission"):
            if item.get("name") in denied:
                raise ValueError(f"{path} grants the lab-only vdm permission {item.get('name')}")

    policy = fs / "system_ext/etc/selinux/system_ext_sepolicy.cil"
    if re.search(r"\(allow\s+player_guest_app\s+gpu_device\s+\(", policy.read_text()):
        raise ValueError(f"{policy} grants lab-only vdm access to gpu_device")


def verify(archive, keys, manifest, patterns, removed, index, other=True, *, lab_log_stream=False):
    images.call(images.VERIFY, "result", archive)
    images.extract("result/super.img", Path("audit"))
    fingerprint = verify_avb(keys / "avb.pem", other)
    # The engine reads the unpacked super image.
    images.call("simg2img", "result/super.img", "super.raw")
    key = Path("release.avbpubkey").read_bytes()
    size, digest = engine.verify(key, Path("result"), Path("super.raw"), index, other)
    print(f"The engine's checks pass. vbmeta {size} bytes, digest {digest}, rollback index {index}")
    fs = Path("audit/fs")
    system_other.verify(fs, key, other)
    signed = signers(fs, keys)
    check_lab_features(fs, Path("audit/apex"), lab_log_stream=lab_log_stream)
    # The signer changed the composer APEX. release.verify_composer compares what is inside.
    images.verify_settings(fs, {**manifest, "composer": None})
    for name in removed:
        part, _, rest = name.partition("/")
        if part in target.LAYOUT and (fs / Path(target.LAYOUT[part]).relative_to("fs") / rest).exists():
            raise ValueError(f"{name} is still in the image")
    if (fs / "odm/etc/selinux/precompiled_sepolicy").read_bytes() != Path("policy").read_bytes():
        raise ValueError("the image does not carry the checked SELinux policy")
    platform = signed["system/system/framework/framework-res.apk"]
    for app in manifest["apps"] + manifest["overlays"]:
        name = app["name"]
        folder = "overlay" if "resources" in app else f"priv-app/{name}"
        apk = f"{app['partition']}/{folder}/{name}.apk"
        if signed[apk] != platform:
            raise ValueError(f"{name} does not share the framework's signer")
        images.call("zipalign", "-c", "-P", "16", "4", fs / apk)

    # Ramdisks and certificate zips are compressed. Search their unpacked copies.
    with ZipFile(archive) as z:
        for entry in z.namelist():
            if entry.endswith("/otacerts.zip") or "/RAMDISK/" in entry and not entry.endswith("/"):
                z.extract(entry, "audit/target")
    for path in Path("audit/target").rglob("otacerts.zip"):
        with ZipFile(path) as z:
            z.extractall(path.parent / "otacerts")
    Path("audit/other").mkdir(exist_ok=True)
    hits = set()
    for tree in (fs, Path("audit/apex"), Path("audit/other"), Path("audit/target"), Path("result")):
        hits |= search(patterns, tree)
    # super.img holds the known leftovers too. Its contents were searched above.
    hits = {(path, name) for path, name in hits if path != "super.img"}
    left = unexpected(hits)
    if left:
        raise ValueError("published test keys remain:\n" + "\n".join(f"  {p}: {n}" for p, n in left))
    for path, name in sorted(hits):
        print(f"Known leftover: {path} mentions the published {name}")
    # Ship the raw image that was checked, so the engine can clone it without a sparse parser.
    Path("super.raw").replace("result/super.img")
    print(f"{len(signed)} signatures, all from the given keys")
    print(f"Root AVB public key SHA-256 {fingerprint}")
    return signed
