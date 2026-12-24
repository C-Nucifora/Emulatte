"""Check the microG signer change without a device. Some tests fetch AOSP files or smali."""

import base64
import contextlib
import hashlib
import io
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile

IMAGE = Path(__file__).resolve().parents[2] / "Android/Image"
MICROG = IMAGE / "microg"
sys.path.insert(0, str(MICROG))
import repack

BASE = "008444ab4b0b846a884dcbe6de97d8d5cd4e7451"
CUTTLEFISH = "2258630a0f683a875b0d84c387e9c4cddd69c406"
TARGET = "services/core/java/com/android/server/pm/parsing/PackageInfoUtils.java"
GOOGLE = "f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83"
JAVA = repack.added_file(repack.PATCH.read_text(), repack.HELPER)

# Just enough of the framework to run MicrogSigning. The certificates are parsed for real.
STUBS = {
    "android/util/Slog.java": """package android.util;
public class Slog { public static int e(String t, String m, Throwable x) { throw new AssertionError(x); } }""",
    "android/os/Binder.java": """package android.os;
public class Binder { public static int uid; public static int getCallingUid() { return uid; } }""",
    "android/os/Process.java": """package android.os;
public class Process { public static final int FIRST_APPLICATION_UID = 10000; }""",
    "android/os/SystemProperties.java": """package android.os;
public class SystemProperties {
    public static boolean getBoolean(String key, boolean otherwise) {
        return Boolean.parseBoolean(System.getProperty(key, String.valueOf(otherwise)));
    }
}""",
    "android/os/UserHandle.java": """package android.os;
public class UserHandle { public static int getAppId(int uid) { return uid % 100000; } }""",
    "android/content/pm/Signature.java": """package android.content.pm;
import java.io.ByteArrayInputStream;
import java.security.cert.*;
import java.util.*;
public class Signature {
    final byte[] bytes;
    public Signature(String hex) { bytes = HexFormat.of().parseHex(hex); }
    Certificate parse() throws CertificateException {
        return CertificateFactory.getInstance("X.509").generateCertificate(new ByteArrayInputStream(bytes));
    }
    public static boolean areExactMatch(SigningDetails details, Signature[] other) {
        return Arrays.equals(details.signatures, other);
    }
    @Override public boolean equals(Object o) { return o instanceof Signature s && Arrays.equals(bytes, s.bytes); }
    @Override public int hashCode() { return Arrays.hashCode(bytes); }
}""",
    "android/content/pm/SigningDetails.java": """package android.content.pm;
import java.security.cert.CertificateException;
public class SigningDetails {
    public @interface SignatureSchemeVersion { int SIGNING_BLOCK_V3 = 3; }
    public final Signature[] signatures, past;
    public SigningDetails(Signature[] signatures, int version) throws CertificateException {
        this(signatures, version, null);
    }
    public SigningDetails(Signature[] signatures, int version, Signature[] past) throws CertificateException {
        this.signatures = signatures;
        this.past = past;
        for (Signature s : signatures) s.parse();
    }
}""",
    "com/android/server/pm/pkg/AndroidPackage.java": """package com.android.server.pm.pkg;
public interface AndroidPackage {
    String getPackageName();
    android.content.pm.SigningDetails getSigningDetails();
}""",
    "com/android/server/pm/parsing/Table.java": """package com.android.server.pm.parsing;
import android.content.pm.*;
import com.android.server.pm.pkg.AndroidPackage;
public class Table {
    static Signature[] signatures(String keys) {
        return java.util.Arrays.stream(keys.split(",")).filter(k -> !k.isEmpty()).map(Signature::new)
                .toArray(Signature[]::new);
    }
    public static void main(String[] args) throws Exception {
        for (String row : args) {
            String[] parts = row.split(" ", -1);
            android.os.Binder.uid = Integer.parseInt(parts[1]);
            SigningDetails actual = new SigningDetails(signatures(parts[2]), 3,
                    parts[3].isEmpty() ? null : signatures(parts[3]));
            SigningDetails reported = MicrogSigning.getReportedSigningDetails(new AndroidPackage() {
                public String getPackageName() { return parts[0]; }
                public SigningDetails getSigningDetails() { return actual; }
            });
            System.out.println(reported == actual ? "real" : reported.signatures.length == 1
                    && reported.past == null && reported.signatures[0].equals(new Signature(System.getProperty("google"))) ? "google" : "wrong");
        }
    }
}""",
}


# Builds small stand-ins for services.jar, one per folder, with the same library the tool uses.
FIXTURE = r"""
import com.android.tools.smali.dexlib2.*;
import com.android.tools.smali.dexlib2.iface.*;
import com.android.tools.smali.dexlib2.immutable.*;
import com.android.tools.smali.dexlib2.immutable.instruction.*;
import com.android.tools.smali.dexlib2.immutable.reference.*;
import com.android.tools.smali.dexlib2.writer.io.FileDataStore;
import com.android.tools.smali.dexlib2.writer.pool.DexPool;
import java.io.File;
import java.util.*;

class Fixture {
    static final String P = "Lcom/android/server/pm/parsing/", OBJECT = "Ljava/lang/Object;";
    static final String PKG = "Lcom/android/server/pm/pkg/AndroidPackage;";
    static final String DETAILS = "Landroid/content/pm/SigningDetails;";

    static Method method(String type, String name, Opcode op, int calls) {
        var body = new ArrayList<ImmutableInstruction>();
        var target = new ImmutableMethodReference(PKG, "getSigningDetails", List.of(), DETAILS);
        for (int i = 0; i < calls; i++) {
            body.add(new ImmutableInstruction35c(op, 1, 1, 0, 0, 0, 0, target));
            body.add(new ImmutableInstruction11x(Opcode.MOVE_RESULT_OBJECT, 0));
        }
        body.add(new ImmutableInstruction10x(Opcode.RETURN_VOID));
        return new ImmutableMethod(type, name, List.of(new ImmutableMethodParameter(PKG, null, null)), "V",
                AccessFlags.STATIC.getValue(), null, null, new ImmutableMethodImplementation(2, body, null, null));
    }

    static ClassDef type(String name, Method... methods) {
        return new ImmutableClassDef(P + name + ";", AccessFlags.PUBLIC.getValue(), OBJECT, null, null,
                null, null, List.of(methods));
    }

    static void write(File folder, ClassDef... types) throws Exception {
        folder.mkdirs();
        var pool = new DexPool(Opcodes.forDexVersion(39));
        for (var type : types) pool.internClass(type);
        pool.writeTo(new FileDataStore(new File(folder, "classes.dex")));
    }

    static ClassDef utils(String method, Opcode op, int calls) {
        return type("PackageInfoUtils", method(P + "PackageInfoUtils;", method, op, calls),
                method(P + "PackageInfoUtils;", "generate", op, 0));
    }

    public static void main(String[] args) throws Exception {
        var root = new File(args[0]);
        var call = Opcode.INVOKE_INTERFACE;
        var good = utils("generateWithComponents", call, 1);
        write(new File(root, "helper"), type("MicrogSigning"));
        write(new File(root, "two_helpers"), type("MicrogSigning"), type("Extra"));
        write(new File(root, "good"), good, type("Other"));
        write(new File(root, "no_class"), type("Other"));
        write(new File(root, "no_call"), utils("generateWithComponents", call, 0));
        write(new File(root, "two_calls"), utils("generateWithComponents", call, 2));
        write(new File(root, "other_method"), utils("renamed", call, 1));
        write(new File(root, "other_opcode"), utils("generateWithComponents", Opcode.INVOKE_VIRTUAL, 1));
        write(new File(root, "already_patched"), good, type("MicrogSigning"));
    }
}

class Dump {
    public static void main(String[] args) throws Exception {
        for (var type : DexFileFactory.loadDexFile(args[0], null).getClasses()) {
            System.out.println(type.getType());
            for (var method : type.getMethods()) {
                for (var instruction : method.getImplementation().getInstructions()) {
                    System.out.println(method.getName() + " " + instruction.getOpcode().name
                            + (instruction instanceof com.android.tools.smali.dexlib2.iface.instruction.ReferenceInstruction r
                                    ? " " + r.getReference() : ""));
                }
            }
        }
    }
}
"""


def constant(name):
    """Join the hex string that initialises one Signature constant."""
    body, = re.findall(rf"Signature {name} = new Signature\((.*?)\);", JAVA, re.S)
    return "".join(re.findall(r'"([0-9a-f]+)"', body))


class Certificates(unittest.TestCase):
    def test_constants_match_the_published_fingerprints(self):
        for name, digest in (("MICROG", repack.SIGNER), ("GOOGLE", GOOGLE)):
            self.assertEqual(hashlib.sha256(bytes.fromhex(constant(name))).hexdigest(), digest)
            self.assertIn(f"// SHA-256 {digest}.", JAVA)

    def test_fetch_and_repack_pin_the_same_releases(self):
        fetch = (MICROG / "fetch.sh").read_text()
        self.assertIn(f"signer={repack.SIGNER}\n", fetch)
        release, = re.findall("^release=(.*)$", fetch, re.M)
        apps = {name: pin for name, pin in repack.pins().items() if name.endswith(".apk")}
        self.assertEqual(set(apps), set(repack.APPS.values()))
        for name, (digest, url) in apps.items():
            self.assertRegex(fetch, rf"fetch {re.escape(url.removeprefix(release + '/'))} "
                                    rf"{re.escape(Path(name).name)} \\\n +{digest}\n")

    @unittest.skipUnless(shutil.which("javac") and shutil.which("java"), "requires a JDK")
    def test_only_apps_see_google_for_exact_name_and_current_key(self):
        microg, google = constant("MICROG"), constant("GOOGLE")
        gms, vending = "com.google.android.gms", "com.android.vending"
        app = 10123
        table = [  # Package, caller, current signers, earlier signers, reported signer
            (gms, app, [microg], [], "google"),
            (vending, app, [microg], [], "google"),
            (gms, 10000, [microg], [], "google"),
            (gms, 1010123, [microg], [], "google"),  # The same app in user 10.
            (gms, 1099001, [microg], [], "google"),  # An isolated process in user 10.
            (gms, app, [google], [], "real"),  # Any other key, including the genuine one, is left alone.
            (vending, app, [google], [], "real"),
            (gms, app, [microg, google], [], "real"),
            (gms, app, [], [], "real"),
            # Only the current key counts. Rotating to microG's key takes microG's private key.
            (gms, app, [google], [microg, google], "real"),
            (gms, app, [microg], [google, microg], "google"),
            ("com.google.android.gsf", app, [microg], [], "real"),
            ("com.google.android.gms.other", app, [microg], [], "real"),
            ("COM.GOOGLE.ANDROID.GMS", app, [microg], [], "real"),
            ("org.example.app", app, [microg], [], "real"),
            ("org.example.app", app, [google], [], "real"),
            # Root, system, phone, keystore, shell and the last platform UID, then phone in user 10.
            *((name, uid, [microg], [], "real") for name in (gms, vending)
              for uid in (0, 1000, 1001, 1017, 2000, 9999, 1001001)),
        ]
        with tempfile.TemporaryDirectory() as temp:
            sources = {**STUBS, "com/android/server/pm/parsing/MicrogSigning.java": JAVA}
            for name, text in sources.items():
                path = Path(temp, "src", name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            subprocess.run(["javac", "--release", "17", "-d", "classes",
                            *(f"src/{name}" for name in sources)], cwd=temp, check=True)
            rows = [" ".join([name, str(uid), ",".join(keys), ",".join(past)])
                    for name, uid, keys, past, _ in table]

            def reported(*flags):
                return subprocess.check_output(["java", "-cp", "classes", f"-Dgoogle={google}", *flags,
                                                "com.android.server.pm.parsing.Table", *rows],
                                               cwd=temp, text=True).split()

            self.assertEqual(reported("-Dro.emulatte.microg=true"), [expected for *_, expected in table])
            # An image without the property reports the real signer in every row.
            for flags in ((), ("-Dro.emulatte.microg=false",)):
                self.assertEqual(reported(*flags), ["real"] * len(table))


class SourcePatch(unittest.TestCase):
    def test_changes_one_call_and_adds_one_class(self):
        text = repack.PATCH.read_text()
        self.assertEqual(re.findall(r"^\+\+\+ b/(.*)$", text, re.M), [repack.HELPER, TARGET])
        edit = text[text.index(f"+++ b/{TARGET}\n"):].splitlines()[1:]
        self.assertEqual([line for line in edit if line.startswith("-")],
                         ["-        final SigningDetails signingDetails = pkg.getSigningDetails();"])
        self.assertEqual([line for line in edit if line.startswith("+")],
                         ["+        final SigningDetails signingDetails = "
                          "MicrogSigning.getReportedSigningDetails(pkg);"])

    def pinned(self, project, commit, name):
        self.assertIn(f"`{commit}`", (IMAGE / "README.md").read_text())
        url = f"https://android.googlesource.com/{project}/+/{commit}/{name}?format=TEXT"
        try:
            with urllib.request.urlopen(url, timeout=60) as response:
                return base64.b64decode(response.read())
        except (urllib.error.URLError, TimeoutError) as error:
            # A missing file means the pin is wrong. Only an unavailable server skips.
            if isinstance(error, urllib.error.HTTPError) and error.code != 429 and error.code < 500:
                raise
            self.skipTest(f"cannot fetch the AOSP file: {error}")

    def test_applies_to_the_pinned_android_file(self):
        data = self.pinned("platform/frameworks/base", BASE, TARGET)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp, TARGET)
            path.parent.mkdir(parents=True)
            path.write_bytes(data)
            subprocess.run(["git", "init", "-q"], cwd=temp, check=True)
            for flag in ("--check", "--index", "--reverse"):
                if flag == "--index":
                    subprocess.run(["git", "add", "."], cwd=temp, check=True)
                subprocess.run(["git", "apply", flag, repack.PATCH], cwd=temp, check=True)
                self.assertEqual(Path(temp, repack.HELPER).exists(), flag == "--index")
            self.assertEqual(path.read_bytes(), data)

    def test_cuttlefish_patches_apply_in_order(self):
        with tempfile.TemporaryDirectory() as temp:
            paths = [Path(temp, name) for name in ("shared/device.mk", "shared/bluetooth/device_vendor.mk")]
            for path in paths:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(self.pinned("device/google/cuttlefish", CUTTLEFISH,
                                             path.relative_to(temp).as_posix()))
            for name in ("cuttlefish.patch", "microg/cuttlefish-microg.patch"):
                subprocess.run(["git", "apply", IMAGE / name], cwd=temp, check=True)
            self.assertIn("$(error Build only aosp_player_cf_arm64_microg here", paths[0].read_text())
            for path in paths:  # Every exception for the player covers the variant too.
                self.assertNotIn("ifneq ($(TARGET_PRODUCT),aosp_player_cf_arm64)", path.read_text())

    @unittest.skipUnless(shutil.which("make"), "requires make")
    def test_patched_tree_builds_no_other_product(self):
        added = [line[1:] for line in (MICROG / "cuttlefish-microg.patch").read_text().splitlines()
                 if line.startswith("+") and not line.startswith("+++")]
        start = added.index("ifneq ($(TARGET_PRODUCT),aosp_player_cf_arm64_microg)")
        guard = "\n".join([*added[start:added.index("endif", start) + 1], "all: ; @:", ""])
        for product, works in (("aosp_player_cf_arm64_microg", True), ("aosp_player_cf_arm64", False),
                               ("aosp_cf_arm64_only_phone", False), ("", False)):
            with self.subTest(product=product):
                result = subprocess.run(["make", "-s", "-f", "-", f"TARGET_PRODUCT={product}"],
                                        input=guard, text=True, capture_output=True)
                self.assertEqual(result.returncode == 0, works, result.stderr)
                self.assertEqual("player_patches remove microg" in result.stderr, not works)

    def test_default_routes_never_mention_it(self):
        words = r"(?i)microg|gmscore|com\.google\.android\.gms|com\.android\.vending|signature.?spoof"
        files = [p for p in IMAGE.parent.rglob("*")
                 if p.is_file() and MICROG not in p.parents and "__pycache__" not in p.parts]
        for path in (IMAGE / "aosp_player_cf_arm64.mk", IMAGE / "remix/remix.py", IMAGE / "remix/payload.json"):
            self.assertIn(path, files)
        for path in files:
            # The build guide documents the variant and the protocol lists its feature word.
            if path not in (IMAGE / "README.md", IMAGE.parent / "GuestService/README.md"):
                with self.subTest(path=path.relative_to(IMAGE.parent)):
                    self.assertNotRegex(path.read_bytes(), words.encode())
        # Check what the default repack would install after it reads the product makefiles.
        manifest = repack.payload.load(repack.remix.HERE / "payload.json")
        for entry in manifest["apps"] + manifest["overlays"] + manifest["files"]:
            self.assertNotIn(MICROG, entry.get("source", entry.get("resources")).parents)
        rest = str({key: value for key, value in manifest.items() if key != "files"})
        self.assertNotRegex(rest.replace(str(IMAGE.parents[1]), "")  # The checkout can have any name.
                            + "".join(entry["destination"] for entry in manifest["files"]), words)


@unittest.skipUnless(shutil.which("javac") and shutil.which("java") and shutil.which("curl"),
                     "requires a JDK and curl")
class ClassEdit(unittest.TestCase):
    """Run the real tool on small jars. It must stop on any jar it does not recognise."""

    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.work = Path(directory.name).resolve()
        cls.smali = cls.work / "baksmali.jar"
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                repack.remix.fetch(cls.smali, *repack.pins()["microg/baksmali.jar"])
        except subprocess.CalledProcessError as error:
            raise unittest.SkipTest(f"cannot fetch smali: {error}")
        source = cls.work / "Fixture.java"
        source.write_text(FIXTURE)
        cls.classpath = f"{cls.smali}{os.pathsep}{cls.work / 'classes'}"
        subprocess.run(["javac", "-cp", cls.smali, "-d", cls.work / "classes", source,
                        MICROG / "RedirectSigning.java"], check=True)
        subprocess.run(["java", "-cp", cls.classpath, "Fixture", cls.work], check=True)
        for name in ("good", "no_class", "no_call", "two_calls", "other_method", "other_opcode",
                     "already_patched"):
            with ZipFile(cls.work / f"{name}.jar", "w") as z:
                z.write(cls.work / name / "classes.dex", "classes.dex")
        with ZipFile(cls.work / "two_classes.jar", "w") as z:
            for entry in ("classes.dex", "classes2.dex"):
                z.write(cls.work / "good/classes.dex", entry)

    def edit(self, jar, helper="helper"):
        output = self.work / "output.dex"
        output.unlink(missing_ok=True)
        result = subprocess.run(["java", "-cp", self.classpath, "RedirectSigning", self.work / f"{jar}.jar",
                                 self.work / helper / "classes.dex", output], text=True, capture_output=True)
        return result, output

    def test_swaps_the_one_call_and_nothing_else(self):
        result, output = self.edit("good")
        self.assertEqual(result.returncode, 0, result.stderr)

        def dump(path):
            return subprocess.check_output(["java", "-cp", self.classpath, "Dump", path], text=True).splitlines()

        package = "Lcom/android/server/pm/pkg/AndroidPackage;"
        details = "Landroid/content/pm/SigningDetails;"
        old = f"generateWithComponents invoke-interface {package}->getSigningDetails(){details}"
        new = (f"generateWithComponents invoke-static Lcom/android/server/pm/parsing/MicrogSigning;"
               f"->getReportedSigningDetails({package}){details}")
        stock = dump(self.work / "good/classes.dex")
        self.assertEqual(stock.count(old), 1)
        stock.remove("Lcom/android/server/pm/parsing/Other;")
        self.assertCountEqual(dump(output), [new if line == old else line for line in stock]
                              + ["Lcom/android/server/pm/parsing/MicrogSigning;"])

    def test_stops_on_a_jar_it_does_not_recognise(self):
        for jar, helper, message in (
            ("no_class", "helper", "expected one stock"),
            ("two_classes", "helper", "expected one stock"),
            ("already_patched", "helper", "expected one stock"),
            ("no_call", "helper", "expected one signer lookup, found 0"),
            ("two_calls", "helper", "expected one signer lookup, found 2"),
            ("other_method", "helper", "unexpected signer lookup"),
            ("other_opcode", "helper", "unexpected signer lookup"),
            ("good", "two_helpers", "expected only"),
        ):
            with self.subTest(jar=jar, helper=helper):
                result, output = self.edit(jar, helper)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertFalse(output.exists())


def profile(keys):
    dexes = struct.pack("<H", len(keys))
    for i, key in enumerate(keys):
        dexes += struct.pack("<3IH", 0x1234, 10 + i, 20 + i, len(key)) + key
    methods = b"compressed methods"
    start = 12 + 16 * 2
    return (b"pro\x00015\x00" + struct.pack("<I", 2) + struct.pack("<4I", 0, start, len(dexes), 0)
            + struct.pack("<4I", 3, start + len(dexes), len(methods), 99) + dexes + methods)


class Repack(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name)

    def test_profile_keys_move_up_by_one(self):
        old = profile([b"services.jar", b"services.jar!1", b"services.jar!2"])
        self.assertEqual(repack.shift_profile(old),
                         profile([b"services.jar!1", b"services.jar!2", b"services.jar!3"]))
        for bad in (b"pro\x00016\x00" + old[8:], profile([b"services.jar", b"services.jar!2"]),
                    profile([b"services.jar!classes2.dex"])):
            with self.assertRaises(ValueError):
                repack.shift_profile(bad)

    def test_only_the_variant_sets_the_property(self):
        self.assertIn(f'SystemProperties.getBoolean("{repack.PROPERTY}", false)', JAVA)
        product = (MICROG / "aosp_player_cf_arm64_microg.mk").read_text()
        self.assertIn(f"\nPRODUCT_SYSTEM_EXT_PROPERTIES += {repack.PROPERTY}=true\n", product)
        manifest = repack.payload.load(repack.remix.HERE / "payload.json")
        default = {name: dict(values) for name, values in manifest["properties"].items()}
        self.assertNotIn(repack.PROPERTY, str(manifest))
        repack.mark(manifest)
        self.assertEqual(manifest["properties"].pop("system_ext"),
                         default.pop("system_ext") | {repack.PROPERTY: "true", repack.FEATURES: "microg"})
        self.assertEqual(manifest["properties"], default)
        with self.assertRaisesRegex(ValueError, "reserved"):
            repack.mark({"properties": {"product": {repack.PROPERTY: "false"}}})

    def jar(self, name, entries):
        path = self.work / name
        with ZipFile(path, "w") as z:
            for entry, data in entries.items():
                z.writestr(entry, data, ZIP_STORED if entry.endswith(".dex") else ZIP_DEFLATED)
        return path

    def test_new_dex_goes_first_and_stock_bytes_stay(self):
        stock = self.jar("stock.jar", {"classes.dex": b"stock", "META-INF/MANIFEST.MF": b"m", "a/b": b"c"})
        dex = self.work / "new.dex"
        dex.write_bytes(b"new")
        for output in ("one.jar", "two.jar"):
            repack.prepend_dex(stock, dex, self.work / output)
        with ZipFile(self.work / "one.jar") as z:
            self.assertEqual(z.namelist(), ["classes.dex", "classes2.dex", "META-INF/MANIFEST.MF", "a/b"])
            self.assertEqual([z.read(n) for n in z.namelist()], [b"new", b"stock", b"m", b"c"])
            self.assertEqual({z.getinfo(n).compress_type for n in ("classes.dex", "classes2.dex")},
                             {ZIP_STORED})
        self.assertEqual((self.work / "one.jar").read_bytes(), (self.work / "two.jar").read_bytes())
        with self.assertRaisesRegex(ValueError, "one dex container"):
            repack.prepend_dex(self.jar("multi.jar", {"classes.dex": b"1", "classes2.dex": b"2"}),
                               dex, self.work / "three.jar")

    def test_finds_every_artifact_that_recorded_the_jar(self):
        def odex(folder, name, text):
            path = self.work / folder / "framework/oat/arm64" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            for suffix in (".odex", ".vdex", ".vdex.fsv_meta"):
                path.with_suffix(suffix).write_bytes(text)
            return {path.with_suffix(s) for s in (".odex", ".vdex", ".vdex.fsv_meta")}

        stale = odex("system/system", "services.odex", b"\0/system/framework/services.jar\0")
        stale |= odex("system_ext", "apex@x@javalib@service-x.jar@classes.odex",
                      b"PCL[/system/framework/services.jar*102027600]")
        odex("system/system", "am.odex", b"PCL[]")
        self.assertEqual(set(repack.stale_artifacts(self.work)), stale)

    def verify(self, entries, listing, signer=repack.SIGNER, prop=f"{repack.PROPERTY}=true"):
        jar = self.jar("services.jar", entries)
        target = self.work / "fs" / repack.SERVICES
        target.parent.mkdir(parents=True, exist_ok=True)
        jar.replace(target)
        props = self.work / "fs/system_ext/etc/build.prop"
        props.parent.mkdir(parents=True, exist_ok=True)
        props.write_text(f"other=1\n{prop}\n")
        (self.work / "microg").mkdir(exist_ok=True)
        (self.work / "audit").mkdir(exist_ok=True)
        self.jar("microg/stock-services.jar", {"classes.dex": b"stock"})
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.work)
        with (patch("repack.images.call"), patch("repack.check_output", return_value=listing),
              patch("repack.packages.certificate", return_value=signer),
              contextlib.redirect_stdout(io.StringIO())):
            repack.verify_spoofing(self.work / "fs")

    def test_verification_rejects_a_missing_change(self):
        package = "  Class descriptor  : 'Lcom/android/server/pm/parsing/"
        call = ("invoke-static {v12}, Lcom/android/server/pm/parsing/MicrogSigning;"
                ".getReportedSigningDetails:(L...;)L...;")
        good = f"{package}MicrogSigning;'\n{package}PackageInfoUtils;'\n{call}\n"
        jar = {"classes.dex": b"new", "classes2.dex": b"stock"}
        self.verify(jar, good)
        for entries, listing, signer in (
            (jar, good.replace(call, ""), repack.SIGNER),
            (jar, good.replace("PackageInfoUtils", "Other"), repack.SIGNER),
            ({"classes.dex": b"stock"}, good, repack.SIGNER),
            ({"classes.dex": b"new", "classes2.dex": b"edited"}, good, repack.SIGNER),
            (jar, good, "0" * 64),
        ):
            with self.assertRaises(ValueError):
                self.verify(entries, listing, signer)
        for prop in ("", f"{repack.PROPERTY}=false"):
            with self.assertRaisesRegex(ValueError, "would do nothing"):
                self.verify(jar, good, prop=prop)


if __name__ == "__main__":
    unittest.main()
