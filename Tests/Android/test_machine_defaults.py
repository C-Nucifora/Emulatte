"""Check the product payload, or set EMULATTE_IMAGE_FS to an extracted remix tree."""

import os
from pathlib import Path
import re
import sys
import unittest

REMIX = Path(__file__).resolve().parents[2] / "Android/Image/remix"
sys.path.insert(0, str(REMIX))
import payload
import remix

HEAP = ("heapstartsize", "heapgrowthlimit", "heapsize", "heaptargetutilization",
        "heapminfree", "heapmaxfree")
DEFAULT = ("8m", "192m", "512m", "0.6", "8m", "16m")
LARGE = ("16m", "256m", "512m", "0.5", "8m", "32m")
GAME_RATE = "ro.surface_flinger.game_default_frame_rate_override"
RATE_SWITCH = "ro.surface_flinger.enable_frame_rate_override"
WORD = "quiet-display-events"
RULES = "system_ext/etc/init/init.emulatte-heap.rc"


class MachineDefaults(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        data = payload.load(REMIX / "payload.json")
        if root := os.environ.get("EMULATTE_IMAGE_FS"):
            fs = Path(root)
            cls.rules = (fs / RULES).read_text()
            system = (fs / "system/system/build.prop").read_text()
            vendor = (fs / "vendor/build.prop").read_text()
            product = (fs / "product/etc/build.prop").read_text()
            stamp = (fs / "system_ext/etc/build.prop").read_text()
            cls.words = re.search(r"^ro\.emulatte\.features=(.*)$", stamp, re.M)[1].split()
        else:
            source, = (f["source"] for f in data["files"] if f["destination"] == RULES)
            cls.rules = source.read_text()
            # CI 17174557 ships the same assignment on system and vendor.
            system = f"{GAME_RATE}=60\n"
            vendor = payload.properties(system, data["properties"]["vendor"])
            product = payload.properties("", data["properties"]["product"])
            cls.words = remix.image_features(data["files"], data["properties"]).split()
        cls.partitions = (system, vendor, product)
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

    def test_product_wins_over_both_stock_game_rates(self):
        # init loads product last, before publishing even the read-only properties.
        rates = [[line for line in text.splitlines() if line.startswith(GAME_RATE + "=")]
                 for text in self.partitions]
        self.assertEqual(rates, [[f"{GAME_RATE}=60"], [f"{GAME_RATE}=60"], [f"{GAME_RATE}=0"]])

    def test_frame_rate_override_is_off_and_named(self):
        lines = [line for text in self.partitions for line in text.splitlines()
                 if line.startswith(RATE_SWITCH)]
        self.assertEqual(lines, [f"{RATE_SWITCH}=false"])
        self.assertIn(f"{RATE_SWITCH}=false", self.partitions[2].splitlines())
        self.assertIn(WORD, self.words)
        # A source build reads its words from these files.
        for path in REMIX.parent.glob("*/*features*.prop"):
            with self.subTest(path=path.name):
                self.assertIn(WORD, path.read_text().split())
