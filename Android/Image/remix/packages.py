"""Build Java apps and static resource overlays with the stock platform certificate."""

import os
import re
import subprocess
from pathlib import Path
from xml.etree import ElementTree as ET

GUEST = "EmulatteGuestService"
LIBRARY = "libplayerguest_jni.so"
VDM_LIBRARY = "libplayer_vdm_jni.so"
JAVA_SOURCES = "src/**/*.java"
JNI_SOURCE = "jni/vsock_peer.c"
MANIFEST = "AndroidManifest.xml"
RESOURCES = "res"


def guest_libraries(app):
    return [LIBRARY, VDM_LIBRARY] if app.get("vdm") else [LIBRARY]


def vdm_sources(source, work, sources):
    handler = source / "src/org/local/emulatte/guest/RequestHandler.java"
    generated = work.absolute() / handler.name
    with generated.open("w") as out:
        subprocess.run(["sed", "-f", source / "vdm/dispatch.sed", handler], stdout=out, check=True)
    if generated.read_text().count('case "vdm.session"') != 1:
        raise ValueError("expected one virtual window dispatch case")
    sources.remove(handler)
    return sources + [generated] + sorted((source / "vdm").glob(JAVA_SOURCES))


def certificate(apk):
    report = subprocess.check_output(["apksigner", "verify", "--print-certs", apk], text=True)
    digests = re.findall(r"certificate SHA-256 digest: ([0-9a-f]{64})", report)
    if len(digests) != 1:
        raise ValueError(f"expected a single signer for {apk}")
    return digests[0]


def build_unsigned(entry, *, jni=None):
    name = entry["name"]
    work = Path(name)
    work.mkdir()

    def run(*args):
        subprocess.run(args, cwd=work, check=True)

    vdm = entry.get("vdm", False)
    version = ["37", "vdm"] if vdm else ["1", "1"]
    link = ["aapt2", "link", "-I", "../framework-res.apk", "--min-sdk-version", "37",
            "--target-sdk-version", "37", "--version-code", version[0], "--version-name", version[1],
            "-o", "raw.apk"]
    if "resources" in entry:
        manifest = work.absolute() / "AndroidManifest.xml"
        manifest.write_text(f"""<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{entry['package']}">
    <application android:hasCode="false" />
    <overlay android:targetPackage="{entry.get('target', 'android')}" android:isStatic="true" android:priority="{entry.get('priority', 999)}" />
</manifest>
""")
        resources = entry["resources"]
        link += ["--auto-add-overlay", "--no-resource-deduping", "--no-resource-removal"]
    else:
        source = entry["source"]
        manifest = source / MANIFEST
        if vdm:
            # The supplement has only feature and permission declarations.
            ET.register_namespace("android", "http://schemas.android.com/apk/res/android")
            merged = ET.parse(manifest)
            merged.getroot()[:0] = list(ET.parse(source / "vdm" / MANIFEST).getroot())
            manifest = work.absolute() / MANIFEST
            merged.write(manifest, encoding="utf-8", xml_declaration=True)
        resources = source / RESOURCES
        link += ["--java", "generated"]
    if resources.is_dir():
        run("aapt2", "compile", "--dir", resources, "-o", "resources.zip")
        link.append("resources.zip")
    run(*link, "--manifest", manifest)

    if "source" in entry:
        sources = sorted(source.glob(JAVA_SOURCES))
        if vdm:
            sources = vdm_sources(source, work, sources)
        sources += sorted((work.absolute() / "generated").rglob("*.java"))
        run("javac", "--release", "17", "-classpath", "../android.jar", "-d", "classes", *sources)
        run("jar", "cf", "app.jar", "-C", "classes", ".")
        # D8 in Build Tools 37 warns about API 37. Both APK SDK levels stay at 37.
        run("d8", "--min-api", "36", "--lib", "../android.jar", "--output", ".", "app.jar")
        files = sorted(p.name for p in work.glob("classes*.dex"))
        if name == GUEST:
            jni = (LIBRARY, JNI_SOURCE, [])
        if jni:
            library, native_source, libraries = jni
            lib = Path("lib/arm64-v8a") / library
            (work / lib.parent).mkdir(parents=True)
            run("../android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android35-clang",
                "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-fPIC", "-shared",
                "-Wl,-z,defs,-z,relro,-z,now,-z,max-page-size=16384", f"-Wl,-soname,{library}",
                "-o", lib, source / native_source, *libraries)
            files.append(lib)
        if vdm:
            lib = Path("lib/arm64-v8a") / VDM_LIBRARY
            run("../android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android35-clang++",
                "-std=c++17", "-Wall", "-Wextra", "-Werror", "-O2", "-fPIC", "-shared",
                "-Wl,-z,defs,-z,relro,-z,now,-z,max-page-size=16384", f"-Wl,-soname,{VDM_LIBRARY}",
                "-fno-exceptions", "-static-libstdc++", "-I../headers", "-o", lib,
                *sorted(source.glob("jni/vdm/*.cpp")), "-landroid", "-lmediandk", "-lnativewindow",
                "-ldl", "-llog")
            files.append(lib)
        # Match mkfs.erofs' fixed timestamp so rebuilds don't change signed bytes.
        for path in files:
            os.utime(work / path, (1230768000, 1230768000))
        run("zip", "-q", "-X", "-0", "raw.apk", *files)

    run("zipalign", "-P", "16", "4", "raw.apk", "aligned.apk")
    return work / "aligned.apk"


def check_alignment(apk):
    subprocess.run(["zipalign", "-c", "-P", "16", "4", apk], check=True)


def build_one(entry, platform):
    aligned = build_unsigned(entry)
    apk = Path("packages") / f"{entry['name']}.apk"
    subprocess.run(["apksigner", "sign", "--key", "keys/platform.pk8", "--cert", "keys/platform.x509.pem",
                    "--v4-signing-enabled", "false", "--out", apk, aligned], check=True)
    check_alignment(apk)
    if certificate(apk) != platform:
        raise ValueError(f"{apk} does not match the stock framework signer")


def build(manifest):
    Path("packages").mkdir()
    platform = certificate("framework-res.apk")
    for entry in manifest["apps"] + manifest["overlays"]:
        build_one(entry, platform)
