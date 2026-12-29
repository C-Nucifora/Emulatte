import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

if __package__:
    from . import compare
else:
    import compare


class Compare(unittest.TestCase):
    def setUp(self):
        self.old = {
            "schema": 1,
            "graphics": {
                "es3": {"extensions": ["GL_A", "GL_B"], "version": "OpenGL ES 3.1"},
                "vulkan": {"devices": [{"name": "GPU", "extensions": ["VK_A"],
                                        "features": {"geometryShader": False}}]},
            },
            "codecs": [{"name": "codec", "type": "video/avc", "encoder": False,
                        "video": {"maxFps": 30}}],
            "errors": [],
        }
        self.new = copy.deepcopy(self.old)

    def test_versions_and_extensions(self):
        self.new["graphics"]["es3"] = {"extensions": ["GL_C", "GL_B"], "version": "OpenGL ES 3.2"}
        device, = self.new["graphics"]["vulkan"]["devices"]
        device["extensions"].append("VK_B")
        device["features"]["geometryShader"] = True
        self.assertEqual(list(compare.changes(self.old, self.new)), [
            "- graphics.es3.extensions GL_A", "+ graphics.es3.extensions GL_C",
            "graphics.es3.version OpenGL ES 3.1 -> OpenGL ES 3.2",
            "+ graphics.vulkan.devices [GPU].extensions VK_B",
            "graphics.vulkan.devices [GPU].features.geometryShader false -> true",
        ])

    def test_codec_type_and_direction_are_part_of_identity(self):
        self.new["codecs"][0]["video"]["maxFps"] = 60
        self.old["codecs"].append({"name": "codec", "type": "video/avc", "encoder": True})
        self.new["codecs"].append({"name": "codec", "type": "video/hevc", "encoder": False})
        self.assertEqual(list(compare.changes(self.old, self.new)), [
            "- codecs codec video/avc encoder", "+ codecs codec video/hevc decoder",
            "codecs [codec video/avc decoder].video.maxFps 30 -> 60",
        ])

    def test_reordered_extensions_and_profiles_are_quiet(self):
        self.new["graphics"]["es3"]["extensions"].reverse()
        profiles = [{"level": 2, "profile": 1}, {"level": 3, "profile": 1}]
        self.old["codecs"][0]["profileLevels"] = profiles
        self.new["codecs"][0]["profileLevels"] = profiles[::-1]
        self.assertEqual(list(compare.changes(self.old, self.new)), [])

    def test_missing_context_and_error(self):
        del self.new["graphics"]["es3"]
        self.new["errors"].append({"path": "graphics.es3", "class": "EglError", "message": "no config"})
        self.assertEqual(list(compare.changes(self.old, self.new)), [
            "+ errors graphics.es3 EglError no config", "- graphics.es3",
        ])

    def test_cross_schema_compares_only_shared_measurements(self):
        self.old["codecs"][0].update(hardwareAccelerated=False, softwareOnly=False)
        self.new.update(schema=2, nativeLibraries=["libvulkan.so"], locationProviders=["gps"],
                        usbManagerAvailable=True)
        self.new["codecs"][0].update(isHardwareAccelerated=False, isSoftwareOnly=True,
                                     isVendor=False, canonicalName="codec", isAlias=False)
        device, = self.new["graphics"]["vulkan"]["devices"]
        device.update(limits={"maxPerStageDescriptorStorageBuffers": 16}, queueFamilies=[])
        device["features"]["variablePointers"] = True
        self.assertEqual(list(compare.changes(self.old, self.new)), [
            "codecs [codec video/avc decoder].softwareOnly false -> true", "schema 1 -> 2"])
        self.assertEqual(list(compare.changes(self.new, self.old)), [
            "codecs [codec video/avc decoder].softwareOnly true -> false", "schema 2 -> 1"])

    def test_schema_two_compares_new_measurements(self):
        self.old.update(schema=2, sharedLibraries=["android.test.runner"])
        self.new.update(schema=2, sharedLibraries=[])
        self.old["codecs"][0]["isVendor"] = False
        self.new["codecs"][0]["isVendor"] = True
        self.assertEqual(list(compare.changes(self.old, self.new)), [
            "codecs [codec video/avc decoder].isVendor false -> true",
            "- sharedLibraries android.test.runner"])

    def test_usb_manager_distinguishes_missing_from_unavailable(self):
        self.old["schema"] = 2
        self.new.update(schema=2, usbManagerAvailable=False)
        self.assertEqual(list(compare.changes(self.old, self.new)), ["+ usbManagerAvailable false"])
        self.old["usbManagerAvailable"] = True
        self.assertEqual(list(compare.changes(self.old, self.new)), ["usbManagerAvailable true -> false"])

    def test_command_line_and_unknown_schema(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"
            command = [sys.executable, "-B", compare.__file__, path, path]
            path.write_text(json.dumps(self.old))
            self.assertEqual(subprocess.check_output(command, text=True), "No changes\n")
            path.write_text('{"schema": 3}')
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("expected probe schema 1", result.stderr)


if __name__ == "__main__":
    unittest.main()
