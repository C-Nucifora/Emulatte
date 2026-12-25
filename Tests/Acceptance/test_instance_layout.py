"""The simulated engine's instances and updates, which the UI smoke test walks."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

TESTS = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(TESTS / "UISmoke"), str(TESTS / "Fixtures")]
import image_fixture
import instances

ENGINE = TESTS / "UISmoke/avo-vmm"


class InstanceLayoutTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="instances-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.key = self.root / "key"
        self.key.write_bytes(image_fixture.android_key())
        self.instance = self.root / "instance"
        self.instance.mkdir(mode=0o700)

    def images(self, index, words=""):
        folder = self.root / ("images-%d-%s" % (index, words.replace("=", "-")))
        if folder.exists():
            return folder
        folder.mkdir()
        for name in ("boot", "init_boot", "vendor_boot", "super", "userdata"):
            (folder / (name + ".img")).write_bytes(("%s %d %s" % (name, index, words)).encode())
        image_fixture.prepare(folder, self.root / (folder.name + ".json"), index)
        return folder

    def engine(self, *arguments, **environment):
        result = subprocess.run(
            [sys.executable, "-B", str(ENGINE), *map(str, arguments)], capture_output=True, text=True,
            env=dict(os.environ, **environment))
        return result.returncode, result.stdout.strip().splitlines(), result.stderr.strip()

    def state(self, **environment):
        code, lines, _ = self.engine("state", "--instance", self.instance, **environment)
        self.assertEqual(code, 0)
        return dict(pair.split("=", 1) for pair in lines[-1].split(" "))

    def start(self, images, label="first", minimum=0):
        """Everything a start does before Android runs. The lock goes at once."""
        held, release, pending = instances.start(self.instance, images, self.key, label, 1, minimum)
        held.close()
        return release, pending

    def update(self, images, label="second", **environment):
        return self.engine("update", images, "--instance", self.instance, "--avb-key", self.key,
                           "--label", label, **environment)

    def revert(self, *options):
        return self.engine("update", "--revert", "--instance", self.instance, "--avb-key", self.key,
                           *options)

    def test_first_start_makes_a_confirmed_instance(self):
        self.assertEqual(self.state(), dict(state="none", clone="yes"))
        release, pending = self.start(self.images(1001))
        self.assertFalse(pending)
        self.assertEqual(release["rollback"], 1001)
        state = self.state()
        self.assertEqual(state["state"], "confirmed")
        self.assertEqual((state["label"], state["boot"], state["rollback"]), ("first", "green", "1001"))
        self.assertEqual(state["data-size"], str(1 << 30))
        self.assertEqual(state["patch-boot"], "2026-11-05")
        self.assertNotIn("attempts", state)
        self.assertNotIn("started", state)
        folder = instances.disks(self.instance, int(state["current"]))
        self.assertEqual(sorted(path.name for path in folder.iterdir()),
                         sorted(instances.SYSTEM + instances.DATA + ("started",)))
        # Another folder there changes nothing, and neither does a label.
        self.start(self.images(1002), label="other")
        self.assertEqual(self.state()["label"], "first")

    def test_a_refused_first_start_leaves_no_instance(self):
        with self.assertRaises(instances.Refusal) as refused:
            self.start(self.images(1001, "behaviour=refuse"))
        self.assertEqual(refused.exception.code, 78)
        self.assertEqual(self.state()["state"], "none")
        incomplete = self.images(1002)
        (incomplete / "super.img").unlink()
        with self.assertRaises(instances.Refusal):
            self.start(incomplete)
        self.assertEqual(self.state()["state"], "none")
        self.start(self.images(1003))
        self.assertGreater(int(self.state()["current"]), 1)

    def test_the_minimum_applies_to_the_release_that_would_run(self):
        first, second = self.images(1001), self.images(1002)
        with self.assertRaisesRegex(instances.Refusal, "verified boot: vbmeta: rollback") as refused:
            self.start(first, minimum=1002)
        self.assertEqual(refused.exception.code, 78)
        self.assertEqual(self.state()["state"], "none")
        self.start(first, minimum=1001)
        before = self.state()
        self.assertGreater(int(before["current"]), 1)
        with self.assertRaisesRegex(instances.Refusal, "verified boot: vbmeta: rollback"):
            self.start(second, minimum=1002)
        self.assertEqual(self.state(), before)

        checks = ("--instance", self.instance, "--avb-key", self.key, "--avb-min-rollback")
        self.assertEqual(self.engine("update", second, *checks, 1003)[0], 78)
        self.assertEqual(self.state(), before)
        self.assertEqual(self.engine("update", second, *checks, 1002)[0], 0)
        pending = self.state()
        self.assertEqual((pending["state"], pending["rollback"]), ("pending", "1001"))
        code, _, error = self.engine("update", "--revert", *checks, 1002)
        self.assertEqual((code, error), (78, "error: verified boot: vbmeta: rollback: simulated"))
        code, _, error = self.revert("--avb-min-rollback", 1002, "--if-unstarted", pending["current"])
        self.assertEqual((code, error), (78, "error: verified boot: vbmeta: rollback: simulated"))
        self.assertEqual(self.state(), pending)
        self.assertEqual(len(list(self.instance.glob("disks-*"))), 2)
        self.assertEqual(self.engine("update", "--revert", *checks, 1001)[0], 0)
        self.assertEqual(self.state(), before)

    def test_an_update_waits_until_its_confirm(self):
        self.start(self.images(1001))
        code, lines, _ = self.update(self.images(1002))
        self.assertEqual(code, 0)
        self.assertTrue(lines[-1].startswith("state=pending attempts=0 "), lines)
        state = self.state()
        self.assertEqual((state["label"], state["previous-label"]), ("second", "first"))
        self.assertGreater(int(state["current"]), int(state["previous"]))
        # The old index stays until the confirm.
        self.assertEqual(state["rollback"], "1001")
        old = instances.disks(self.instance, int(state["previous"]))
        new = instances.disks(self.instance, int(state["current"]))
        # The new Android runs on copies of the data disks.
        with (new / "userdata.img").open("rb") as disk:
            self.assertEqual(disk.read(20), b"opened by first\n    ")

        _, pending = self.start(self.images(1003))
        self.assertTrue(pending)
        self.assertEqual(self.state()["attempts"], "1")
        with (old / "userdata.img").open("rb") as disk:
            self.assertEqual(disk.read(16), b"opened by first\n")
        with self.assertRaisesRegex(ValueError, "the current disks are %s" % state["current"]):
            instances.confirm(self.instance, int(state["previous"]))
        instances.confirm(self.instance, int(state["current"]))
        after = self.state()
        self.assertEqual((after["state"], after["label"], after["rollback"]),
                         ("confirmed", "second", "1002"))
        self.assertFalse(old.exists())
        # Sending it twice is safe.
        instances.confirm(self.instance, int(state["current"]))
        self.assertEqual(self.state(), after)

    def test_state_rechecks_the_manifest_if_confirmation_removes_a_disk(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        is_file = Path.is_file
        confirmed = False

        def confirm_after_last_name(path):
            nonlocal confirmed
            found = is_file(path)
            if path == old / instances.DATA[-1] and not confirmed:
                confirmed = True
                instances.confirm(self.instance, int(pending["current"]))
            return found

        with patch.object(Path, "is_file", confirm_after_last_name):
            line = instances.state_line(self.instance)
        self.assertFalse(old.exists())
        self.assertTrue(line.startswith("state=confirmed "), line)
        self.assertEqual(line, instances.state_line(self.instance))

    def test_state_tolerates_only_the_folder_being_retired(self):
        self.start(self.images(1001))
        remove = shutil.rmtree

        def inspect(folder):
            seen.append(instances.state_line(self.instance))
            extra = self.instance / "disks-99"
            extra.mkdir()
            self.assertEqual(instances.state_line(self.instance),
                             "state=damaged reason=unknown-disks")
            extra.rmdir()
            remove(folder)
            seen.append(instances.state_line(self.instance))

        for revert in (True, False):
            with self.subTest(revert=revert):
                self.assertEqual(self.update(self.images(1002))[0], 0)
                current = int(self.state()["current"])
                seen = []
                with patch.object(shutil, "rmtree", inspect):
                    if revert:
                        instances.revert(self.instance, self.key)
                    else:
                        instances.confirm(self.instance, current)
                final = instances.state_line(self.instance)
                self.assertTrue(final.startswith("state=confirmed "), final)
                self.assertEqual(seen, [final, final])

    def test_next_update_finishes_interrupted_cleanup(self):
        for revert in (True, False):
            with self.subTest(revert=revert):
                self.instance = self.root / ("revert" if revert else "confirm")
                self.instance.mkdir(mode=0o700)
                self.start(self.images(1001))
                self.assertEqual(self.update(self.images(1002))[0], 0)
                pending = self.state()
                number = int(pending["current" if revert else "previous"])
                retired = instances.disks(self.instance, number)
                with patch.object(shutil, "rmtree", side_effect=PermissionError) as remove:
                    with self.assertRaises(PermissionError):
                        if revert:
                            instances.revert(self.instance, self.key)
                        else:
                            instances.confirm(self.instance, int(pending["current"]))
                    before = (self.instance / instances.MANIFEST).read_bytes()
                    with self.assertRaises(PermissionError):
                        instances.update(self.instance, self.images(1003), self.key, "third")
                    remove.assert_called_with(retired)
                    self.assertEqual((self.instance / instances.MANIFEST).read_bytes(), before)
                self.assertEqual(self.state()["state"], "confirmed")
                (retired / "boot.img").unlink()
                self.assertEqual(self.update(self.images(1003))[0], 0)
                self.assertFalse(retired.exists())
                instances.confirm(self.instance, int(self.state()["current"]))
                self.assertEqual(self.state()["state"], "confirmed")

    def test_interrupted_cleanup_preserves_unknown_files_and_active_disks(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        old = instances.disks(self.instance, int(pending["previous"]))
        extra = old / "unexpected"
        extra.write_bytes(b"keep")
        with self.assertRaises(instances.Refusal):
            instances.confirm(self.instance, int(pending["current"]))
        self.assertEqual(self.update(self.images(1003))[0], 81)
        self.assertEqual(extra.read_bytes(), b"keep")
        extra.unlink()
        _, manifest, _ = instances.read(self.instance)
        active = instances.disks(self.instance, manifest["current"])
        for number in (manifest["current"], manifest["next"], True):
            with self.subTest(number=number):
                instances.save(self.instance, dict(manifest, dropping=number))
                self.assertEqual(self.state(), dict(state="damaged", reason="manifest"))
                self.assertEqual(self.update(self.images(1003))[0], 81)
                self.assertTrue((active / "userdata.img").is_file())
                self.assertTrue((old / "userdata.img").is_file())

    def test_a_failed_manifest_save_keeps_both_folders(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        with patch.object(instances, "save", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                instances.confirm(self.instance, int(pending["current"]))
            with self.assertRaises(OSError):
                instances.revert(self.instance, self.key)
        self.assertEqual(self.state(), pending)

    def test_a_stop_that_somebody_asked_for_is_not_an_attempt(self):
        self.start(self.images(1001))
        self.update(self.images(1002))
        self.start(self.images(1002))
        self.start(self.images(1002))
        self.assertEqual(self.state()["attempts"], "2")
        instances.asked_to_stop(self.instance)
        self.assertEqual(self.state()["attempts"], "1")

    def assert_guard_refused(self, number):
        before = self.state()
        code, _, error = self.revert("--if-unstarted", number)
        self.assertEqual(code, 80, error)
        self.assertTrue(error.startswith("error: update: not-unused: "), error)
        self.assertEqual(self.state(), before)
        for name in ("current", "previous"):
            self.assertTrue(instances.disks(self.instance, int(before[name])).is_dir())

    def test_a_normal_stop_does_not_make_used_disks_safe_to_discard(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        self.start(self.images(1002))
        instances.asked_to_stop(self.instance)
        state = self.state()
        self.assertEqual((state["attempts"], state["started"]), ("0", "yes"))
        self.assert_guard_refused(state["current"])
        with open(instances.disks(self.instance, int(state["current"])) / "userdata.img", "rb") as disk:
            self.assertEqual(disk.readline(), b"opened by second\n")
        self.assertEqual(self.revert()[0], 0)

    def test_automatic_revert_requires_the_same_unused_disks_under_lock(self):
        self.start(self.images(1001))
        before = self.state()
        self.assertEqual(self.update(self.images(1002))[0], 0)
        pending = self.state()
        self.assertEqual(pending["started"], "no")
        current = pending["current"]
        self.assert_guard_refused(pending["previous"])
        with instances.lock(self.instance):
            code, _, error = self.revert("--if-unstarted", current)
            self.assertEqual(code, 81)
            self.assertIn("instance: busy", error)
        self.assertEqual(self.state(), pending)
        self.assertEqual(self.revert("--avb-min-rollback", 1001, "--if-unstarted", current)[0], 0)
        self.assertEqual(self.state(), before)
        self.assertEqual(self.update(self.images(1003))[0], 0)
        self.assert_guard_refused(current)

    def test_an_interrupted_start_counts_even_without_a_marker(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        kind, manifest, _ = instances.read(self.instance)
        self.assertEqual(kind, "pending")
        manifest["attempts"] = 1
        instances.save(self.instance, manifest)
        self.assertEqual(self.state()["started"], "yes")
        self.assert_guard_refused(manifest["current"])

    def test_an_uncertain_marker_does_not_permit_automatic_revert(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        current = int(self.state()["current"])
        with patch.object(Path, "lstat", side_effect=PermissionError):
            with self.assertRaisesRegex(instances.Refusal, "update: not-unused"):
                instances.revert(self.instance, self.key, if_unstarted=current)
        folder = instances.disks(self.instance, current)
        (folder / "started").symlink_to("missing")
        self.assert_guard_refused(current)

    def test_automatic_revert_keeps_both_releases_if_a_disk_is_missing_or_truncated(self):
        self.start(self.images(1001))
        self.assertEqual(self.update(self.images(1002))[0], 0)
        state = self.state()
        current = state["current"]
        manifest = self.instance / instances.MANIFEST
        before = manifest.read_bytes()
        folders = [instances.disks(self.instance, int(state[field])) for field in ("current", "previous")]
        for folder in folders:
            for name in ("userdata.img", "metadata.img", "super.img"):
                with self.subTest(folder=folder, name=name):
                    disk = folder / name
                    saved = self.root / name
                    disk.rename(saved)
                    if name != "super.img":
                        disk.write_bytes(b"short")
                    code, _, error = self.revert("--if-unstarted", current)
                    self.assertEqual(code, 80, error)
                    self.assertTrue(error.startswith("error: update: not-unused: "), error)
                    self.assertEqual(manifest.read_bytes(), before)
                    self.assertTrue(all(path.is_dir() for path in folders))
                    if name == "userdata.img":
                        self.assertEqual(self.revert()[0], 81)
                    saved.replace(disk)
        self.assertEqual(self.state(), state)

    def test_guard_is_only_valid_for_revert(self):
        self.start(self.images(1001))
        before = self.state()
        base = ("--instance", self.instance, "--avb-key", self.key)
        for args in [("state", "--instance", self.instance, "--if-unstarted", 1),
                     ("update", self.images(1002), *base, "--if-unstarted", 1),
                     ("update", "--revert", *base, "--if-unstarted", "bad")]:
            self.assertNotEqual(self.engine(*args)[0], 0)
        for bad in ["0", "-1", "+1", "1.0", "4294967296"]:
            self.assertIn("expected a positive disk number", self.revert("--if-unstarted", bad)[2])
        self.assertEqual(self.state(), before)

    def test_going_back_restores_the_old_release_and_its_data(self):
        self.start(self.images(1001))
        before = self.state()
        original = instances.disks(self.instance, int(before["current"])) / "userdata.img"
        # The simulator rewrites the boot stamp but copies the rest of the first page.
        with original.open("r+b") as disk:
            disk.seek(1024)
            disk.write(b"first note")
        self.update(self.images(1002))
        pending = instances.disks(self.instance, int(self.state()["current"])) / "userdata.img"
        with pending.open("rb") as disk:
            disk.seek(1024)
            self.assertEqual(disk.read(10), b"first note")
        self.start(self.images(1002))
        with pending.open("r+b") as disk:
            disk.seek(1024)
            disk.write(b"newer note")
        code, lines, _ = self.revert()
        self.assertEqual(code, 0)
        self.assertEqual(self.state(), before)
        self.assertTrue(lines[-1].startswith("state=confirmed "))
        self.assertFalse(pending.exists())
        with original.open("rb") as disk:
            self.assertEqual(disk.read(16), b"opened by first\n")
            disk.seek(1024)
            self.assertEqual(disk.read(10), b"first note")
        self.assertEqual(len(list(self.instance.glob("disks-*"))), 1)
        code, _, error = self.revert()
        self.assertEqual((code, error), (80, "error: update: not-pending: nothing to go back from"))

    def test_a_release_that_fails_at_its_first_start_changes_nothing(self):
        self.start(self.images(1001))
        self.update(self.images(1002, "behaviour=refuse"))
        with self.assertRaises(instances.Refusal) as refused:
            self.start(self.images(1002))
        self.assertEqual(refused.exception.code, 78)
        self.assertEqual(refused.exception.line, "error: verified boot: vbmeta: hash: simulated")
        # The checks come before the count.
        pending = self.state()
        self.assertEqual((pending["attempts"], pending["started"]), ("0", "no"))
        self.assertEqual(self.revert("--if-unstarted", pending["current"])[0], 0)

    def test_failures_while_an_update_waits_have_their_own_codes(self):
        self.start(self.images(1001))
        for words, code in (("behaviour=crash", 70), ("behaviour=wipe", 82)):
            self.update(self.images(1002, words))
            with self.assertRaises(instances.Refusal) as refused:
                self.start(self.images(1002))
            self.assertEqual(refused.exception.code, code)
            self.assertEqual(self.state()["attempts"], "1")
            self.revert()

    def test_update_refusals_leave_the_state_as_it_was(self):
        code, _, error = self.update(self.images(1002))
        self.assertEqual((code, error), (81, "error: instance: none: simulated"))
        self.start(self.images(1001))
        before = self.state()
        other = self.root / "other-key"
        other.write_bytes(b"another key")
        cases = [
            (self.update(self.images(1000)), 78, "verified boot: vbmeta: rollback"),
            (self.update(self.images(1002, "behaviour=unsigned")), 78, "verified boot: vbmeta: signature"),
            (self.update(self.images(1003, "boot=2026-10-05")), 80, "update: older"),
            (self.update(self.images(1004), SMOKE_CLONE="no"), 80, "update: no-clone"),
            (self.update(self.images(1005), SMOKE_SPACE="no"), 80, "update: no-space"),
            (self.engine("update", self.images(1006), "--instance", self.instance, "--avb-key", other), 79,
             str(self.instance)),
        ]
        for (code, _, error), expected, start in cases:
            self.assertEqual(code, expected, error)
            self.assertTrue(error.startswith("error: " + start), error)
            self.assertEqual(self.state(), before)
        self.assertEqual(self.state(SMOKE_CLONE="no")["clone"], "no")
        self.assertEqual(self.update(self.images(1007))[0], 0)
        self.assertGreater(int(self.state()["current"]), int(before["current"]) + 1)
        code, _, error = self.update(self.images(1008))
        self.assertEqual(code, 80)
        self.assertTrue(error.startswith("error: update: pending"), error)

    def test_states_that_never_start(self):
        (self.instance / "disks.manifest").write_text("old")
        self.assertEqual(self.state(), dict(state="old-layout"))
        with self.assertRaises(instances.Refusal) as refused:
            self.start(self.images(1001))
        self.assertEqual((refused.exception.code, refused.exception.line),
                         (81, "error: instance: old-layout: simulated"))
        (self.instance / "disks.manifest").unlink()

        self.start(self.images(1002))
        manifest = self.instance / instances.MANIFEST
        saved = manifest.read_text()
        manifest.unlink()
        # A lost manifest never counts as a first start, so nothing is made anew.
        self.assertEqual(self.state(), dict(state="damaged", reason="no-manifest"))
        with self.assertRaises(instances.Refusal):
            self.start(self.images(1003))
        manifest.write_text("{")
        self.assertEqual(self.state()["reason"], "manifest")
        manifest.write_text(saved)
        self.assertEqual(self.state()["state"], "confirmed")
        (self.instance / "disks-9").mkdir()
        self.assertEqual(self.state()["reason"], "unknown-disks")
        (self.instance / "disks-9").rmdir()
        folder = next(self.instance.glob("disks-*"))
        os.truncate(folder / "userdata.img", 5)
        self.assertEqual(self.state()["reason"], "disks")
        manifest.write_text(saved.replace('"layout": 1', '"layout": 2'))
        self.assertEqual(self.state(), dict(state="new-layout"))

    def test_only_one_engine_or_update_holds_an_instance(self):
        held, _, _ = instances.start(self.instance, self.images(1001), self.key, "first", 1)
        code, _, error = self.update(self.images(1002))
        self.assertEqual(code, 81)
        self.assertTrue(error.startswith("error: instance: busy"), error)
        # `state` takes no lock.
        self.assertEqual(self.state()["state"], "confirmed")
        held.close()
        self.assertEqual(self.update(self.images(1002))[0], 0)

    def test_a_folder_that_others_can_read_is_refused(self):
        os.chmod(self.instance, 0o755)
        self.assertEqual(self.engine("state", "--instance", self.instance)[0], 1)


if __name__ == "__main__":
    unittest.main()
