"""Instance changes during a start or an update, using the layout tests' fixtures."""

from concurrent.futures import ThreadPoolExecutor
import fcntl
import os
from pathlib import Path
from unittest.mock import patch

import instances


class InstanceChanges:
    def test_restart_without_install_images_refuses_to_replace_missing_disks(self):
        images = self.images(1001)
        self.start(images)
        runtime = self.root / "run"
        runtime.mkdir(mode=0o700)
        self.start(runtime)
        self.assertEqual(self.state()["state"], "confirmed")
        # The disks disappear after the app asks for state but before the engine starts.
        for name in ("disks-1", instances.MANIFEST):
            (self.instance / name).rename(self.root / name)
        before = self.files(self.instance)
        with self.assertRaises(instances.Refusal):
            self.start(runtime)
        self.assertEqual(self.files(self.instance), before)
        self.assertEqual(self.state()["state"], "none")
        # The same start with the cached images would have installed a new disk.
        self.start(images)
        self.assertEqual(self.state()["state"], "confirmed")

    def test_saving_the_manifest_leaves_the_target_of_a_partial_link_alone(self):
        other = self.root / "other"
        other.write_bytes(b"another instance")
        partial = self.instance / "instance.manifest.partial"
        partial.symlink_to(other)
        images = self.images(1001)
        try:
            self.start(images)
        except (OSError, instances.Refusal):
            refused = True
        else:
            refused = False
        self.assertEqual((other.read_bytes(), refused), (b"another instance", True))

    def test_cleanup_leaves_files_behind_a_replaced_folder_alone(self):
        self.start(self.images(1001))
        images = self.images(1002)
        self.assertEqual(self.update(images)[0], 0)
        other = self.root / "other"
        other.mkdir(mode=0o700)
        for path in (self.instance / "disks-1").iterdir():
            (other / path.name).write_bytes(b"another instance " + os.fsencode(path.name))
        before = self.files(other)
        inspect = instances.retirement_files
        aside = self.root / "aside"

        def after_inspection(folder, **options):
            entries = inspect(folder, **options)
            folder.rename(aside)
            folder.symlink_to(other)
            return entries

        with instances.start(self.instance, images, self.key, "second", 1)[0] as held:
            # Leave the confirmed update's cleanup to the next start.
            with patch.object(instances, "try_clear_retired"):
                instances.confirm(self.instance, 2, held)
        with patch.object(instances, "retirement_files", after_inspection):
            with self.assertRaises((OSError, instances.Refusal)):
                self.start(images)
        self.assertTrue(aside.is_dir(), "replaced the folder after inspection")
        self.assertEqual(self.files(other), before)

    def test_a_relative_open_uses_the_callers_folder_during_another_start(self):
        second = self.root / "second"
        second.mkdir(mode=0o700)
        (self.instance / "second").mkdir(mode=0o700)

        def open_second():
            with instances.Held(Path("second")) as held:
                return os.fstat(held.folder)

        previous = Path.cwd()
        try:
            os.chdir(self.root)
            with instances.Held(self.instance) as first, ThreadPoolExecutor() as pool:
                with first.inside():
                    # The second open must finish while the first folder is still in use.
                    opened = pool.submit(open_second).result(timeout=5)
                    self.assertTrue(os.path.samestat(opened, second.stat()))
                    self.assertTrue(Path.cwd().samefile(self.root))
                self.assertTrue(Path.cwd().samefile(self.root))
        finally:
            os.chdir(previous)

    def test_state_sees_a_held_lock_even_with_a_second_name(self):
        lock = self.instance / "vm.lock"
        with lock.open("w") as file:
            fcntl.flock(file, fcntl.LOCK_EX)
            self.assertEqual(self.state().get("held"), "yes")
            os.link(lock, self.root / "another-name")
            self.assertEqual(self.state().get("held"), "yes")
        self.assertNotIn("held", self.state())
