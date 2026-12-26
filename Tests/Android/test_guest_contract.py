"""Run with python3 -B Tests/Android/test_guest_contract.py. No Android tools needed.

Checks that the guest service's source files agree before a full AOSP build.
"""

import re
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path


ANDROID = Path(__file__).resolve().parents[2] / "Android"
GUEST = ANDROID / "GuestService"
VERIFY = ANDROID / "Image/verify-images.sh"
PORTS = ANDROID / "Image/input/input-port-associations.xml"
AUDIO = ANDROID / "Image/audio/primary_audio_policy_configuration.xml"
NAME = "{http://schemas.android.com/apk/res/android}name"

# Whether each permission's protectionLevel has the privileged flag, from the API 37
# platform manifest. Only those need a privapp allowlist entry. Look up new permissions there.
PRIVILEGED = {
    "android.permission.START_ACTIVITIES_FROM_BACKGROUND": True,
    "android.permission.REBOOT": True,
    "android.permission.MANAGE_TIME_AND_ZONE_DETECTION": True,
    "android.permission.WRITE_SECURE_SETTINGS": True,
    "android.permission.MODIFY_DAY_NIGHT_MODE": True,
    "android.permission.CHANGE_CONFIGURATION": True,
    "android.permission.WRITE_SETTINGS": False,
    "android.permission.FORCE_STOP_PACKAGES": True,
    "android.permission.REQUEST_INSTALL_PACKAGES": False,
    "android.permission.REQUEST_DELETE_PACKAGES": False,
    "android.permission.READ_CLIPBOARD_IN_BACKGROUND": False,
    "android.permission.ACCESS_WIFI_STATE": False,
    "android.permission.CHANGE_WIFI_STATE": False,
}


class GuestPackageTests(unittest.TestCase):
    def setUp(self):
        self.manifest = ET.parse(GUEST / "AndroidManifest.xml").getroot()
        self.package = self.manifest.get("package")
        self.application = self.manifest.find("application")

    def source(self, component):
        name = component.get(NAME)
        name = self.package + name if name.startswith(".") else name
        return GUEST / "src" / (name.replace(".", "/") + ".java")

    def attribute(self, component, name):
        return component.get(NAME.replace("}name", "}" + name))

    def test_privileged_permissions_are_allowlisted(self):
        # Android stops booting if a priv-app requests a privileged permission not listed here.
        requested = {p.get(NAME) for p in self.manifest.findall("uses-permission")}
        self.assertLessEqual(requested, set(PRIVILEGED), "look up the new protectionLevel")
        allowlist = ET.parse(GUEST / f"privapp-permissions-{self.package}.xml").getroot()
        allowed = {p.get("name") for block in allowlist.findall("privapp-permissions")
                   if block.get("package") == self.package for p in block.findall("permission")}
        self.assertEqual(allowed, {p for p in requested if PRIVILEGED[p]})

    def test_only_the_foreground_reader_gets_log_access(self):
        log = "android.permission.READ_LOGS"
        self.assertNotIn(log, {p.get(NAME) for p in self.manifest.findall("uses-permission")})
        folder = GUEST / "LogReader"
        reader = ET.parse(folder / "AndroidManifest.xml").getroot()
        self.assertEqual([p.get(NAME) for p in reader.findall("uses-permission")], [log])
        self.assertIsNone(self.attribute(reader.find("application"), "persistent"))
        permissions = ET.parse(folder / f"privapp-permissions-{reader.get('package')}.xml")
        block, = permissions.findall("privapp-permissions")
        self.assertEqual(block.get("package"), reader.get("package"))
        self.assertEqual([p.get("name") for p in block], [log])

    def test_appearance_change_keeps_the_log_reader_alive(self):
        reader = ET.parse(GUEST / "LogReader/AndroidManifest.xml").getroot()
        activity, = reader.findall("application/activity")
        self.assertEqual(activity.get(NAME), ".LogActivity")
        self.assertEqual(self.attribute(activity, "configChanges"), "uiMode")

    def test_no_silent_power_over_other_apps(self):
        # Each has a route that asks the user. Holding one would remove the question.
        requested = {p.get(NAME) for p in self.manifest.findall("uses-permission")}
        for name in ("INSTALL_PACKAGES", "DELETE_PACKAGES", "CLEAR_APP_USER_DATA",
                     "DELETE_CACHE_FILES", "INTERNAL_DELETE_CACHE_FILES"):
            self.assertNotIn("android.permission." + name, requested)

    def test_locked_image_reply_uses_only_build_properties(self):
        source = self.source(self.application).with_name("ImageInfo.java").read_text()
        fields = re.findall(r'\.put\("([^"]+)", SystemProperties\.get\("([^"]+)"\)\)', source)
        features = re.findall(r'\.put\("features", new JSONArray\(Wire\.imageFeatures\(\s*'
                              r'SystemProperties\.get\("([^"]+)"\)\)\)\)', source)
        self.assertEqual(features, ["ro.emulatte.features"])
        self.assertEqual(len(fields) + len(features), source.count(".put("))
        self.assertCountEqual(fields, [
            ("revision", "ro.emulatte.revision"),
            ("payloadSHA256", "ro.emulatte.payload_sha256"),
            ("stockBuild", "ro.emulatte.stock_build"),
            ("fingerprint", "ro.build.fingerprint"),
            ("release", "ro.build.version.release"),
            ("sdk", "ro.build.version.sdk"),
            ("type", "ro.build.type"),
            ("securityPatch", "ro.build.version.security_patch"),
        ])

    def test_selinux_selects_the_guest_domain(self):
        # Otherwise the service runs as platform_app, which cannot listen on vsock.
        policy = GUEST / "sepolicy/private"
        lines = [line.split() for line in (policy / "seapp_contexts").read_text().splitlines()
                 if line.strip() and not line.startswith("#")]
        entries = [dict(field.split("=", 1) for field in line) for line in lines]
        app = {"user": "_app", "seinfo": "platform", "isPrivApp": "true", "name": self.package}
        outputs = {"domain", "type", "level", "levelFrom"}
        domains = [entry["domain"] for entry in entries
                   if {k: v for k, v in entry.items() if k not in outputs} == app]
        self.assertEqual(len(domains), 1, entries)
        types = [name for path in policy.glob("*.te")
                 for name in re.findall(r"^type\s+(\w+)", path.read_text(), re.M)]
        self.assertIn(domains[0], types)

    def test_list_uses_the_same_system_check_as_app_details(self):
        apps = self.source(self.application).with_name("Apps.java").read_text()
        self.assertIn('.put("system", AppPackages.isSystem(info.activityInfo.applicationInfo))', apps)

    def test_components_resolve(self):
        # The build accepts a missing class. Android fails when it instantiates the component.
        for component in (self.application, *self.application):
            if component.get(NAME) is None:  # For example, <meta-data android:resource>.
                continue
            with self.subTest(component=component.get(NAME)):
                self.assertTrue(self.source(component).is_file())
                if component.find("intent-filter") is not None:
                    # Android 12 and later reject the package without an explicit value.
                    self.assertIn(self.attribute(component, "exported"), ("true", "false"))

    def test_mac_folder_provider_can_attach(self):
        action = "android.content.action.DOCUMENTS_PROVIDER"
        provider, = [p for p in self.application.findall("provider")
                     if action in {a.get(NAME) for a in p.findall("intent-filter/action")}]
        # DocumentsProvider.attachInfo throws if any of these differ, killing the process.
        self.assertEqual(self.attribute(provider, "exported"), "true")
        self.assertEqual(self.attribute(provider, "grantUriPermissions"), "true")
        for access in ("readPermission", "writePermission"):
            self.assertEqual(
                self.attribute(provider, access) or self.attribute(provider, "permission"),
                "android.permission.MANAGE_DOCUMENTS")
        # The code builds its document URIs from its own copy of the authority.
        authority = re.findall(r'\bAUTHORITY = "([^"]+)"', self.source(provider).read_text())
        self.assertEqual(authority, [self.attribute(provider, "authorities")])

    def test_notification_listener_can_bind(self):
        action = "android.service.notification.NotificationListenerService"
        listener, = [s for s in self.application.findall("service")
                     if action in {a.get(NAME) for a in s.findall("intent-filter/action")}]
        # Android ignores a listener that other apps could bind.
        self.assertEqual(self.attribute(listener, "permission"),
                         "android.permission.BIND_NOTIFICATION_LISTENER_SERVICE")

    def test_accessibility_bridge_can_bind(self):
        action = "android.accessibilityservice.AccessibilityService"
        bridge, = [s for s in self.application.findall("service")
                   if action in {a.get(NAME) for a in s.findall("intent-filter/action")}]
        # Android skips a service that other apps could bind, and logs only a warning.
        self.assertEqual(self.attribute(bridge, "permission"),
                         "android.permission.BIND_ACCESSIBILITY_SERVICE")
        meta, = bridge.findall("meta-data")
        self.assertEqual(meta.get(NAME), "android.accessibilityservice")
        config = ET.parse(GUEST / "res" / (self.attribute(meta, "resource")[1:] + ".xml")).getroot()
        self.assertEqual(self.attribute(config, "accessibilityEventTypes"), "typeAllMask")
        self.assertEqual(self.attribute(config, "canRetrieveWindowContent"), "true")
        self.assertEqual(self.attribute(config, "isAccessibilityTool"), "true")
        # Touch exploration would turn every click from the Mac into an exploring touch.
        self.assertEqual(self.attribute(config, "accessibilityFlags"),
                         "flagRetrieveInteractiveWindows")


class AudioPolicyTests(unittest.TestCase):
    def test_no_stub_outputs(self):
        # Cuttlefish's audio HAL accepts MMAP and offloaded streams but never plays them.
        module = ET.parse(AUDIO).getroot()
        mixes = {p.get("name"): p.get("flags", "") for p in module.iter("mixPort")}
        self.assertIn("primary output", mixes)
        for name, flags in mixes.items():
            self.assertNotRegex(flags, "MMAP|OFFLOAD", name)
        # The HAL aborts on start if a route names a port that is not there.
        ports = set(mixes) | {p.get("tagName") for p in module.iter("devicePort")}
        for route in module.iter("route"):
            self.assertLessEqual({route.get("sink"), *route.get("sources").split(",")}, ports)


class TouchPortTests(unittest.TestCase):
    def verdict(self, root):
        """Return the image verifier's result for one port table."""
        with tempfile.TemporaryDirectory() as temp:
            (Path(temp) / "python3").symlink_to(sys.executable)
            archive = Path(temp) / "target_files.zip"
            with zipfile.ZipFile(archive, "w") as target:
                target.writestr("VENDOR/etc/" + PORTS.name, ET.tostring(root))
            # The other checks fail because this archive holds only the port table.
            report = subprocess.run(["/bin/bash", VERIFY, temp, archive], env={"PATH": "."},
                                    cwd=temp, capture_output=True, text=True).stdout
        lines = [line for line in report.splitlines()
                 if "input ports map all 16" in line or "does not map the engine's 16" in line]
        self.assertEqual(len(lines), 1, report)
        return lines[0].split()[0]

    def test_verifier_checks_every_port(self):
        # A wrong entry gives no error in Android. Touches just reach the wrong display.
        self.assertEqual(self.verdict(ET.parse(PORTS).getroot()), "PASS")
        for n in range(16):
            for field in ("display", "input"):
                with self.subTest(port=n, duplicated=field):
                    root = ET.parse(PORTS).getroot()
                    root[n].set(field, root[(n + 1) % 16].get(field))
                    self.assertEqual(self.verdict(root), "FAIL")
        with self.subTest("complete and unique, but two touchscreens swapped"):
            root = ET.parse(PORTS).getroot()
            first, last = root[0].get("input"), root[15].get("input")
            root[0].set("input", last)
            root[15].set("input", first)
            self.assertEqual(self.verdict(root), "FAIL")


class ProtectedContentTests(unittest.TestCase):
    """Android blanks protected windows on a virtual display that is not marked secure.

    The streaming role grants CAPTURE_SECURE_VIDEO_OUTPUT to a holder whose manifest asks for it.
    So neither the display flag nor the permission may appear.
    """

    def test_virtual_displays_are_private_and_only_get_redacted_content(self):
        window = (GUEST / "vdm/src/org/local/emulatte/guest/vdm/AppWindow.java").read_text()
        flags = re.search(r"int FLAGS = (.*?);", window, re.S).group(1)
        self.assertEqual(set(re.findall(r"VIRTUAL_DISPLAY_FLAG_(\w+)", flags)),
                         {"TRUSTED", "OWN_CONTENT_ONLY"})
        self.assertIn(".setFlags(FLAGS)", window)
        for source in GUEST.rglob("*.java"):
            text = source.read_text()
            for word in ("VIRTUAL_DISPLAY_FLAG_SECURE", "LOCK_STATE_ALWAYS_UNLOCKED"):
                self.assertNotIn(word, text, source.name)

    def test_mirror_has_no_output_until_the_sensitive_window_check_passes(self):
        guest = GUEST / "src/org/local/emulatte/guest"
        mirror = (guest / "CaptureMirror.java").read_text()
        self.assertEqual(re.findall(r"setFlags\(DisplayManager.VIRTUAL_DISPLAY_FLAG_(\w+)\)", mirror),
                         ["AUTO_MIRROR"])
        self.assertIn('getMethod("setSensitiveContentProtectionEnabled", boolean.class)'
                      '.invoke(mirror, true)', mirror)
        self.assertIn('getMethod("isSensitiveContentProtectionEnabled")', mirror)
        self.assertIn('result.getSurface() != null', mirror)
        self.assertIn('Display.FLAG_SECURE | Display.FLAG_SUPPORTS_PROTECTED_BUFFERS', mirror)
        self.assertEqual(mirror.count(".setSurface("), 1)
        self.assertLess(mirror.index("new CaptureProbe("), mirror.index("mirror.setSurface("))
        probe = (guest / "CaptureProbe.java").read_text()
        self.assertIn("panel.setContentSensitivity(View.CONTENT_SENSITIVITY_SENSITIVE)", probe)
        self.assertNotIn("LayoutParams.FLAG_SECURE", probe)
        self.assertIn("!Build.IS_DEBUGGABLE", mirror)
        self.assertIn('"emulatte_lab_capture", 0) != 1', mirror)
        self.assertIn("case MIRROR -> mCreateMirror.check()", probe)
        self.assertLess(probe.index("panel.setContentSensitivity"), probe.index("marker.setVisibility"))

    def test_probe_callbacks_cannot_quit_before_window_cleanup(self):
        probe = (GUEST / "src/org/local/emulatte/guest/CaptureProbe.java").read_text()
        self.assertNotIn(".quit(", probe)
        self.assertEqual(probe.count("::quit"), 1)
        self.assertIn("new ProbeLoop(Looper.myLooper()::quit)", probe)
        self.assertLess(probe.index("loop.attach("), probe.index("background.show()"))
        self.assertIn("panel::dismiss, background::dismiss", probe)
        self.assertIn("reader.setOnImageAvailableListener(null, null)", probe)
        self.assertIn("green.removeCallbacks(showPanel)", probe)
        self.assertIn("handler.removeCallbacks(check)", probe)

    def test_mirroring_flag_uses_the_class_in_the_stock_framework(self):
        mirror = (GUEST / "src/org/local/emulatte/guest/CaptureMirror.java").read_text()
        # SYSTEM/framework/framework.jar in Cuttlefish target files 17174557.
        name = "com.android.internal.hidden_from_bootclasspath.android.companion.virtualdevice.flags.Flags"
        self.assertIn(f'"{name}"', mirror)
        self.assertNotIn('"android.companion.virtualdevice.flags.Flags"', mirror)
        self.assertIn('getMethod("supportSingleAppMirroring")', mirror)
        self.assertLess(mirror.index('unavailable("mirroring_flag_off")'),
                        mirror.index('step("mirroring_flag_checked")'))

    def test_only_development_dispatch_can_log_the_private_probe(self):
        guest = GUEST / "src/org/local/emulatte/guest"
        handler = guest / "RequestHandler.java"
        self.assertIn("null /* lab trace */", handler.read_text())
        generated = subprocess.check_output(
            ["sed", "-f", GUEST / "vdm/dispatch.sed", handler], text=True)
        self.assertEqual(generated.count("CaptureLog.sink()"), 1)
        sink = (GUEST / "vdm/src/org/local/emulatte/guest/CaptureLog.java").read_text()
        self.assertIn('Build.IS_DEBUGGABLE ? line -> Log.i("EmulatteCapture", line) : null', sink)
        self.assertIn(".probeFrame(", (guest / "CaptureProbe.java").read_text())
        self.assertNotIn(".probeFrame(", (guest / "CaptureMirror.java").read_text())
        trace = (guest / "CaptureTrace.java").read_text()
        self.assertIn("getMessage()", trace)
        self.assertNotIn(".token", trace)

    def test_only_the_development_guest_can_request_a_nonsecure_mirror(self):
        for manifest in GUEST.rglob("AndroidManifest.xml"):
            names = {node.get(NAME) for node in ET.parse(manifest).iter()
                     if node.tag.startswith("uses-permission")}
            expected = ({"android.permission.CAPTURE_VIDEO_OUTPUT"}
                        if manifest == GUEST / "vdm/AndroidManifest.xml" else set())
            self.assertEqual({name for name in names if "CAPTURE" in name}, expected, manifest)
            self.assertNotIn("android.permission.RECORD_SENSITIVE_CONTENT", names, manifest)
            self.assertNotIn("android.permission.REQUEST_COMPANION_PROFILE_APP_STREAMING",
                             names, manifest)
        # The optional association uses NEARBY_DEVICE_STREAMING. The only reference to
        # the app streaming role is the runtime refusal if the guest somehow holds it.
        for source in GUEST.rglob("*.java"):
            text = source.read_text()
            self.assertNotIn("DEVICE_PROFILE_APP_STREAMING", text, source)
            role = "android.app.role.COMPANION_DEVICE_APP_STREAMING"
            self.assertNotIn("APP_STREAMING", text.replace(f'.isRoleHeld("{role}")', ""), source)


if __name__ == "__main__":
    unittest.main()
