"""Check the product payload, or set EMULATTE_IMAGE_FS to an extracted remix tree."""

import os
from pathlib import Path
import re
import sys
import unittest

REMIX = Path(__file__).resolve().parents[2] / "Android/Image/remix"
sys.path.insert(0, str(REMIX))
import payload

HEAP = ("heapstartsize", "heapgrowthlimit", "heapsize", "heaptargetutilization",
        "heapminfree", "heapmaxfree")
DEFAULT = ("8m", "192m", "512m", "0.6", "8m", "16m")
LARGE = ("16m", "256m", "512m", "0.5", "8m", "32m")
RULES = "system_ext/etc/init/init.emulatte-heap.rc"


class MachineDefaults(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        data = payload.load(REMIX / "payload.json")
        if root := os.environ.get("EMULATTE_IMAGE_FS"):
            fs = Path(root)
            cls.rules = (fs / RULES).read_text()
            vendor = (fs / "vendor/build.prop").read_text()
        else:
            source, = (f["source"] for f in data["files"] if f["destination"] == RULES)
            cls.rules = source.read_text()
            vendor = payload.properties("", data["properties"]["vendor"])
        cls.defaults = dict(re.findall(r"^dalvik\.vm\.(heap\w+)=(\S+)$", vendor, re.M))

    def test_every_whole_size_has_one_early_trigger(self):
        lines = [line.strip() for line in self.rules.splitlines()
                 if line.strip() and not line.startswith("#")]
        split = lines.index("on emulatte-heap-6144")
        self.assertCountEqual(lines[:split:2], [
            f"on early-init && property:ro.boot.ddr_size={size * 1024}MB"
            for size in range(6, 17)
        ])
        self.assertEqual(lines[1:split:2], ["trigger emulatte-heap-6144"] * 11)
        for line in lines[split + 1:]:
            self.assertRegex(line, r"^setprop dalvik\.vm\.heap\w+ \S+$")

    def test_heap_at_zygote_start(self):
        overrides = dict(re.findall(r"^\s*setprop dalvik\.vm\.(heap\w+) (\S+)$", self.rules, re.M))
        profiles = {f"{size * 1024}MB": LARGE for size in range(6, 17)}
        for size in ("", "4096MB", "5120MB", "6143MB", "8193MB", "17408MB", "8192", "8GB"):
            profiles[size] = DEFAULT
        for size, expected in profiles.items():
            with self.subTest(ddr_size=size):
                values = self.defaults.copy()
                if f"on early-init && property:ro.boot.ddr_size={size}" in self.rules.splitlines():
                    values.update(overrides)
                self.assertEqual(values, dict(zip(HEAP, expected)))
