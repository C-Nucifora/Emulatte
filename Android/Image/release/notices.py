#!/usr/bin/env -S python3 -B
"""List files to check for missing notices in a finished Android image."""

import argparse
import gzip
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from contextlib import ExitStack, redirect_stdout
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import BadZipFile, ZipFile
from zlib import error as ZlibError

import compare
import kernel
import remix
import sdk_payload
import webview_credits
from notice_index import SDK, index

CHECKOUT = compare.HERE.parents[2]
ROOTS = {"system": "system/system", "system_ext": "system_ext", "product": "product", "vendor": "vendor"}
PROGRAMS = ("bin", "lib", "lib64", "app", "priv-app")
APEX_NOTICE = "assets/NOTICE.html.gz"
LGPL = re.compile(rb"\bGNU\s+(?:LESSER|LIBRARY)\s+GENERAL\s+PUBLIC\s+LICENSE\b")
APACHE_SHA256 = "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"
LGPL21_SHA256 = "dc626520dcd53a22f727af3ee42c770e56c97a64fe3adb063799d8ab032fe551"
SUPPLEMENTS = {
    "Android/GuestService/LICENSE": APACHE_SHA256,
    "Android/GuestService/NOTICE": "01f9350a658db1c79f111796e29c831d5766c9ec80aaa21d95efe65337de468d",
    "ThirdParty/Android/Protobuf/LICENSE": "6e5e117324afd944dcf67f36cf329843bc1a92229a8cd9bb573d7a83130fea7d",
    "ThirdParty/Android/Protobuf/LICENSE-APACHE": APACHE_SHA256,
    "ThirdParty/Android/Protobuf/NOTICE": "507c830f3e63286338675eff5d4c3e28e66cc6052e9d3a2a06ed1daa70ab9395",
    "ThirdParty/Android/libfuse/LICENSE": "b8832d9caaa075bbbd2aef24efa09f8b7ab66a832812d88c602da0c7b4397fad",
    "ThirdParty/Android/libfuse/LGPL2.txt": LGPL21_SHA256,
    "ThirdParty/Android/libfuse/NOTICE": "73b9a97e60aa9fe1daaae22ee303ea6669a6dff47389a5fbcce6596d235e70db",
    "ThirdParty/Android/Composer/NOTICE": "20f18eca1800a9a65b19719905149c9de2a61bdf8d42da8bc2e94bbe3634b496",
    "ThirdParty/Android/FEC/NOTICE": "3af1b50a5cd19f0d8e02bf9f6f958f38c2939668f563770aaf55e79f68170066",
    "ThirdParty/Android/Fonts/NOTICE": "275b679558f5c27050c22fd73907eca97bbda96887002b1425385d102da68232",
    "ThirdParty/Android/Fonts/Roboto-OFL.txt": "061402327a96aadb0bfb694a960ed289ecd38d383e396243831ab81feb109c41",
    "ThirdParty/Android/Boot.md": "82141ba6b0682d43326a653b83a2d5598be885ce7d78c1ed772a37c4f35e3151",
    "ThirdParty/Android/Kernel/COPYING": "fb5a425bd3b3cd6071a3a9aff9909a859e7c1158d54d32e07658398cd67eb6a0",
    "ThirdParty/Android/Kernel/LICENSES/exceptions/Linux-syscall-note":
        "8e378ab93586eb55135d3bc119cce787f7324f48394777d00c34fa3d0be3303f",
    "ThirdParty/Android/Kernel/LICENSES/preferred/GPL-2.0":
        "8780e78a1a737e127f25a65f6d95269bffd36158dc261114de7859b490bfc5aa",
    "ThirdParty/Android/Kernel/Microdroid/GPL-2.0": "f6b78c087c3ebdf0f3c13415070dd480a3f35d8fc76f3d02180a407c1c812f79",
    "ThirdParty/Android/Kernel/NOTICE": "5c715514e39ddcfe7ea31e1dbe5264c4c17fa906a6f8d7290731ad5e4555a80a",
    "ThirdParty/Android/Kernel/virtio-media/LICENSE": "3b8f1d358534badfd256d93143899d4d6ed5923ffe5b2a38fb8d464049cda6d1",
    "ThirdParty/Android/Microdroid/LLVM/NOTICE":
        "869c33cf60f2270fe9583c220ac5bf93e1dc101e90987e53cbe6d381d2fda52d",
    "ThirdParty/Android/Microdroid/strace/COPYING":
        "df862ba273812c589fd69acc74197a25d38c5295baccab00a62d39d1894c0253",
    "ThirdParty/Android/Microdroid/strace/CREDITS":
        "3d0ef1157c7407a2cd744c20887d127cda8f556359d87eb6dd31bf26e82b3c74",
    "ThirdParty/Android/Microdroid/strace/NOTICE":
        "b2a6bc53d062ee89b3ee60e273a94b8455fcabc13bb539faa25102471ae55bd3",
    "ThirdParty/Android/Microdroid/e2fsprogs/CREDITS":
        "7c5fee3e0a5cde25a2e8faea6dd7445cd4d48e8dcef2cdfa3c8a55fb8e2c2ce1",
    "ThirdParty/Android/Microdroid/e2fsprogs/ERROR-TABLES":
        "9c9a9d11dc8f5a473c3dcef7de0e1d5997127fec8520221047c7570c8d5c8766",
    "ThirdParty/Android/Microdroid/e2fsprogs/NOTICE":
        "5da5ef153e559c1d990d4c3eedbedd4442db892d37eae1f35fff069de8ec9020",
    "ThirdParty/Android/Microdroid/e2fsprogs/lib/et/com_right.NOTICE":
        "af69f02131013388385d0fe40b2c8eacf711021310248ca53f8c99cee7136bea",
    "ThirdParty/Android/Microdroid/e2fsprogs/lib/uuid/COPYING":
        "9b718a9460fed5952466421235bc79eb49d4e9eacc920d7a9dd6285ab8fd6c6d",
    "ThirdParty/Android/Microdroid/FUSE/NOTICE":
        "1be4afbf0e699c676925f8094855ed8f22c655a0898bc177bd0175095fa0682b",
    "ThirdParty/Android/Microdroid/Rust/protobuf/NOTICE":
        "a8a84a468f2f84833a57fece8997fd5712f79c8bf7ae12790e3fa7c690fb5d24",
    "ThirdParty/Android/Microdroid/Rust/shared_child/NOTICE":
        "bbea97dea12bcbda034d042f30c075f520d76d8d887edb1a22fe299c670a789e",
    "ThirdParty/Android/Microdroid/Rust/zip/NOTICE":
        "b1f6381c2a2fb8b2126281b655245d1a48cb30a0383d00d1f462951fbc44a487",
    "ThirdParty/Android/WebView/NOTICE":
        "677ed0b6e745e2fe0fe1d31d36d5fb035382359032437377f4cb0ce8fa68182a",
    "ThirdParty/Android/WebView/Rust/better_any/LICENCE-Apache":
        "769f80b5bcb42ed0af4e4d2fd74e1ac9bf843cb80c5a29219d1ef3544428a6bb",
    "ThirdParty/Android/WebView/Rust/better_any/NOTICE":
        "016e9601eece6c48812a24c7a1a74e03425312337c5921793b9f8230b393e1c2",
    "ThirdParty/Android/WebView/V8/NOTICE":
        "badf566f61cb597deb47c2e7333be03c292b2b81360eecae09032f8392f5854b",
    "ThirdParty/Android/WebView/V8/glibc/LICENSE":
        "b634ab5640e258563c536e658cad87080553df6f34f62269a21d554844e58bfe",
    "ThirdParty/Android/WebView/V8/utf8-decoder/LICENSE":
        "3f712e5fbdfdbd5ee7d9b8c8152580220df55de47f4eba2f26c95c4de19ad096",
    "ThirdParty/Android/Terminal/NOTICE": "c189c0cc61a49332ce8db0d065652d3a2c6ebc384b9b6c11ab462153154fccd7",
    "ThirdParty/Android/Terminal/AVF/NOTICE": "92f989d8bfd76f9593157e805642fbc4929a375445dfa4fec688a970523e89ff",
    "ThirdParty/Android/Terminal/Frameworks/NOTICE":
        "5f28c11f8b1b3f97b9d42c74b85371ebf4127f241b799279bcecd69f7ee542dc",
    "ThirdParty/Android/Terminal/LLVM/NOTICE":
        "28e3f2f2090174c817053faabf63914265287930c6f30e3bbd8c1aa1819642b4",
    "ThirdParty/Android/Terminal/Native/NOTICE":
        "49e922622bc80c3c88a474d3ea2fd8761a3497fb87cc9c46f4a879c0772350ae",
    "ThirdParty/Android/Terminal/Rust/COPYRIGHT-library.html":
        "592ea218c47b2b50c8d8c53bf44512856fc93942e6686cca55e64311363681c0",
    "ThirdParty/Android/Terminal/Rust/NOTICE":
        "2ec3d6335e2f06fa809447ccc9262c90295485a1b3da8323674505161eaef497",
    "ThirdParty/Android/Terminal/Rust/Unicode-3.0.txt":
        "f5062c9a188d81dfe66b56db4182dcf9e4b17c0d9b0d311a8e20b3a1b075c443",
    "ThirdParty/Android/Terminal/Rust/compiler-builtins/LICENSE.txt":
        "ab6eec6caf0fa5775e411c7a8bc6a45c4ef2956b0980b157ab74fc5cd62a928b",
    "ThirdParty/Android/Terminal/Rust/compiler-builtins/libm/LICENSE.txt":
        "3823dda7cf046602f4b4e77ec8e227863dc4736037cc85bb33d9f19febe16bb7",
    "ThirdParty/Android/Terminal/Rust/crates/NOTICE":
        "fecc9a0839592170271aca7ce4f19f9bb9714e5b1f6702374e9b10d3c489cafd",
    "ThirdParty/Android/Terminal/Weston/COPYING": "fdb65868f65d0fbdb05c2d3b779e10ce9969fa0c4b9262ba4f260e87086ab860",
    "ThirdParty/Android/Terminal/musl/COPYRIGHT": "b870108ec5e7790e9f9919064f1b9421d62d5f9b0e6c230c6adf7ea2da62e97b",
    "ThirdParty/Android/Terminal/musl/NOTICE": "7603763e56d231b68605d7a70738bf00342e36662a78b90bb94955aa6b576a84",
    "ThirdParty/Android/U-Boot/LICENSE": "7e354ab349b7c11f1fe93639c3096bfe2bb4591659caaa712e2ee101299cf1d4",
    "ThirdParty/Android/U-Boot/Licenses/Exceptions": "ef1e9499f4a4f2a7a3bf35f18f5f9b0174eba9d6ec5489c4b73dc3889b304477",
    "ThirdParty/Android/U-Boot/Licenses/README": "79feed9f3865276aa9acb7fdc5ea2aba63d2f2502eda0327c10af03c8f639db2",
    "ThirdParty/Android/U-Boot/Licenses/gpl-2.0.txt": "8177f97513213526df2cf6184d8ff986c675afb514d4e68a404010521b880643",
    "ThirdParty/Android/U-Boot/Licenses/bsd-2-clause.txt": "3139f288c2e4cbe4a8c0e8c13c82661f3c798d446e1fbbc27a48a69aa7b4ec0d",
    "ThirdParty/Android/U-Boot/Licenses/bsd-3-clause.txt": "e27a3e87706b3aa5ff2e50eaafe2e6ed5397fbf2d7679eaf444a6d000518a3a6",
    "ThirdParty/Android/U-Boot/Licenses/lgpl-2.1.txt": LGPL21_SHA256,
    "ThirdParty/Android/U-Boot/Licenses/mit.txt": "bd53240dd357ae51323b0522fa033d79e1d947178bc4811f8a02101d30855946",
    "ThirdParty/Android/U-Boot/dtc/BSD-2-Clause": "6313108c23efffa36948f8b2cff1560a5935373b527b0e1a837cc77e6ed1bacd",
    "ThirdParty/Android/U-Boot/dtc/README.license": "78e1e1ce5728a990d59c7de61d4741c49185d5129daf783b386380a214328d68",
    "ThirdParty/Android/U-Boot/libxbc/COPYING": APACHE_SHA256,
    "ThirdParty/Android/U-Boot/NOTICE": "f76853082f865bf9719e76d1d51e0301c028b605429d83aa60b10698a5c66659",
}


def apex_notice(path):
    with ZipFile(path) as archive:
        count = archive.namelist().count(APEX_NOTICE)
        if not count:
            return None
        if count > 1:
            raise ValueError(f"duplicate notice in {path.name}")
        data = archive.read(APEX_NOTICE)
    body = gzip.decompress(data)
    if not body.strip():
        raise ValueError(f"empty notice in {path.name}")
    return {"sha256": hashlib.sha256(data).hexdigest(), "lgplPhrase": bool(LGPL.search(body))}


def partition(root, name):
    """Use Android paths. Never count a symlink as another copy of its target."""
    if root.is_symlink() or root.parent.is_symlink() or not root.is_dir():
        raise ValueError(f"missing partition directory for {name}")
    archive = root / "etc/NOTICE.xml.gz"
    if archive.parent.is_symlink() or archive.is_symlink():
        raise ValueError(f"{name} notice is a symlink")
    data = archive.read_bytes()
    strict, paths, bodies = index(gzip.decompress(data))
    programs, links, files = set(), set(), set()
    apexes = {}
    for path, link in compare.entries(root):
        relative = path.relative_to(root)
        android = f"/{name}/{relative.as_posix()}"
        if link:
            links.add(android)
        else:
            files.add(android)
            if relative.parts[0] in PROGRAMS:
                programs.add(android)
            if path.suffix == ".apex":
                apexes[android] = apex_notice(path)
    sdk = {path for path, ids in paths.items() if SDK in ids}
    referenced = {key for ids in paths.values() for key in ids}
    return {
        "sha256": hashlib.sha256(data).hexdigest(),
        "strictXml": strict,
        "indexedPaths": len(paths),
        "missingContentIds": sorted(referenced - bodies),
        "programFiles": len(programs),
        "unlisted": sorted(programs - paths.keys()),
        "sdkAgreement": {"files": sorted(sdk & files), "links": sorted(sdk & links),
                         "absent": sorted(sdk - files - links)},
        "apexes": apexes,
    }


def inventory(fs, identity):
    result = {"kind": "emulatte-image-notices", "format": 1, "identity": identity, "partitions": {}}
    for name, directory in ROOTS.items():
        try:
            result["partitions"][name] = partition(fs / directory, name)
        except (ET.ParseError, BadZipFile, EOFError, ZlibError, OSError, ValueError, KeyError) as error:
            raise ValueError(f"cannot read notices in {name}: {error}") from error
    return result


def save_credits(fs, output):
    name = "/product/app/webview/webview.apk"
    apk = sdk_payload.installed_path(fs, name, "files")
    credits = webview_credits.inspect(apk, output)
    credits["apk"] = name
    return credits


def export_supplements(fs, directory, identity):
    """Stage the files beside the destination so one rename publishes the set."""
    with tempfile.TemporaryDirectory(dir=directory.parent, prefix=".notices-") as tmp:
        stage = Path(tmp)
        filename = "webview-credits.bin"
        credits = save_credits(fs, stage / filename)
        credits["output"] = filename
        files = {filename: {"sha256": credits["htmlSha256"], "bytes": credits["htmlBytes"]}}
        for name, expected in SUPPLEMENTS.items():
            source = CHECKOUT / name
            if source.resolve(strict=True) != source or not source.is_file():
                raise ValueError(f"expected a regular licence file at {name}")
            data = source.read_bytes()
            if hashlib.sha256(data).hexdigest() != expected:
                raise ValueError(f"SHA-256 mismatch for {name}")
            path = stage / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            files[name] = {"sha256": expected, "bytes": len(data)}
        manifest = {
            "kind": "emulatte-image-supplemental-notices", "format": 1, "identity": identity,
            "scope": ("For review only. The repository notices refer to Android CI build 17174557. "
                      "Check them against the finished image. They do not establish permission to distribute it."),
            "webviewCredits": credits, "files": files,
        }
        (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        # Another export may have finished while we unpacked the image.
        if os.path.lexists(directory):
            raise FileExistsError(f"{directory} already exists")
        stage.rename(directory)
    return credits | {"output": str(directory / filename)}


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path, help="folder holding the nine release images")
    parser.add_argument("--work", type=Path, help="release.py work directory, by default the release's parent")
    parser.add_argument("--compare-sdk", action="store_true",
                        help="compare SDK notice paths with cached Android target files offline")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--webview-credits", type=Path, metavar="FILE",
                        help="save the verified WebView credits to a new file offline")
    output.add_argument("--supplemental-notices", type=Path, metavar="DIR",
                        help="save verified WebView credits and Android licences offline for review "
                             "in a new directory outside the release and repository")
    args = parser.parse_args(argv)
    folder = args.release.resolve(strict=True)
    work = (args.work or folder.parent).resolve(strict=True)
    if work.is_relative_to(CHECKOUT):
        parser.error("choose a work directory outside the repository")
    build, target = remix.DEFAULT_BUILD, remix.DEFAULT_TARGET
    cache = work / "cache" / f"{build}-{target}"
    credits = args.webview_credits.absolute() if args.webview_credits else None
    if credits and credits.parent.resolve().is_relative_to(folder):
        parser.error("save WebView credits outside the release folder")
    directory = args.supplemental_notices
    if directory:
        directory = directory.parent.resolve(strict=True) / directory.name
        if directory.is_relative_to(folder) or directory.is_relative_to(CHECKOUT):
            parser.error("save supplemental notices outside the release folder and repository")
        if os.path.lexists(directory):
            parser.error(f"{directory} already exists")
    offline = args.compare_sdk or credits is not None or directory is not None
    if offline:
        kernel.check_images(folder)
        identity = compare.identity(folder)
    if args.compare_sdk:
        pins, _, target_file = remix.pins(argparse.Namespace(build=build, target=target, guest_only=False))
        archive = cache / target_file
        remix.fetch(archive, *pins[target_file], offline=True)
    with tempfile.TemporaryDirectory(dir=work, prefix="notices-") as tmp, ExitStack() as restore:
        # The tools run from the scratch directory and prepend their own JDK to PATH.
        # Leave it before cleanup, including when a licence or image check fails.
        restore.callback(os.chdir, Path.cwd())
        for key in ("HOME", "TMPDIR", "TZ", "JAVA_HOME", "PATH"):
            if key in os.environ:
                restore.callback(os.environ.__setitem__, key, os.environ[key])
            else:
                restore.callback(os.environ.pop, key, None)
        os.chdir(tmp)
        os.environ.update(HOME=tmp, TMPDIR=tmp, TZ="UTC")
        with redirect_stdout(sys.stderr):
            compare.tools(cache, offline=offline)
        compare.verified_boot(folder, Path(tmp))
        fs = Path("fs")
        fs.mkdir()
        for name in ROOTS:
            compare.out("fsck.erofs", f"--extract={fs}/{name}", f"lp/{name}_a.img")
        report = inventory(fs, identity if offline else compare.identity(folder))
        if args.compare_sdk:
            report["sdkPayload"] = sdk_payload.check(fs, archive, report["partitions"])
            report["targetFilesSha256"] = pins[target_file][0]
        if offline and compare.identity(folder) != identity:
            raise ValueError("release images changed during the comparison")
        if directory:
            report["webviewCredits"] = export_supplements(fs, directory, identity)
            report["supplementalNotices"] = str(directory / "manifest.json")
        elif credits:
            report["webviewCredits"] = save_credits(fs, credits)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (BadZipFile, EOFError, ZlibError, OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"notices: {error}")
