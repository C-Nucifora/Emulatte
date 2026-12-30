"""Exercise the optional device driver replay without building a kernel."""

import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Android/Image/release"))
import replay_phone_drivers as replay


class DriverReplayTests(unittest.TestCase):
    def test_orders_cover_every_compilation_unit_once(self):
        text = (replay.HERE / "phone-driver-order.txt").read_text()
        names = {line.split()[0]: None for line in text.splitlines()}
        orders = replay.driver_orders(text, names)
        self.assertEqual(len(orders), 51)
        self.assertEqual(sum(map(len, orders.values())), 317)
        self.assertEqual(orders["cfg80211.ko"], [2, 0, 4, 1, 8, 3, 11, 9, 10, 12, 13, 15, 14,
                                               16, 17, 18, 19, 20, 5, 6, 7])

    def test_missing_extra_duplicate_or_invalid_orders_fail(self):
        for text in ("", "b.ko 0 1", "a.ko 0 1\nb.ko 1 0", "a.ko 1 0\na.ko 0 1", "a.ko", "a.ko 0",
                     "a.ko 1 1", "a.ko 1 2", "a.ko -1 0", "a.ko 0 ?"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                replay.driver_orders(text, {"a.ko": None})

    def test_every_copy_must_match_exact_bytes(self):
        with ZipFile(io.BytesIO(), "w") as archive:
            archive.writestr("ramdisk/a.ko", b"one")
            archive.writestr("vendor/a.ko", b"two")
            result = replay.exact("a.ko", b"one", archive, ["ramdisk/a.ko"])
            self.assertEqual(result["bytes"], 3)
            self.assertEqual(result["sha256"], replay.compare.sha256(b"one"))
            for paths in ([], ["absent"], ["vendor/a.ko"], ["ramdisk/a.ko", "vendor/a.ko"]):
                with self.subTest(paths=paths), self.assertRaises(ValueError):
                    replay.exact("a.ko", b"one", archive, paths)

    def test_check_extra_sources_before_running_the_compiler(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(replay.subprocess, "run") as run:
            src = Path(folder).resolve()
            (src / "dwarves").mkdir()
            (src / "dwarves/dwarf_loader.c").write_text("changed")
            with self.assertRaisesRegex(ValueError, "SHA-256 tree"):
                replay.build_pahole(src, src, src, {})
            run.assert_not_called()

    def test_control_and_replay_use_separate_pahole_options(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(replay.subprocess, "run") as run:
            work = Path(folder)
            (work / "a.stripped").write_bytes(b"module")
            env = {"PATH": "tools"}
            for order in (None, [2, 0, 1]):
                result = replay.encode(work, work / "vmlinux", work / "pahole", work / "a.ko", order, work, env)
                self.assertEqual(result, b"module")
            control, ordered = run.call_args_list[::3]
            args = control.args[0]
            self.assertLess(args.index(f"--btf_features={replay.FEATURES}"), args.index("--reproducible_build"))
            self.assertNotIn("EMULATTE_CU_ORDER", control.kwargs["env"])
            self.assertNotIn("--reproducible_build", ordered.args[0])
            self.assertIn("-j3", ordered.args[0])
            self.assertEqual(ordered.kwargs["env"]["EMULATTE_CU_ORDER"], "2,0,1")
            self.assertEqual(env, {"PATH": "tools"})
