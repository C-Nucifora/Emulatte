"""Check the archive selection in the Android 17 build guide."""

from pathlib import Path
import subprocess
import tempfile
import unittest


README = (Path(__file__).resolve().parents[2] / "Android/Image/README.md").read_text()
HELPER = "player_archives() {" + README.split("player_archives() {", 1)[1].split("\n```", 1)[0]
PRODUCT = "aosp_player_cf_arm64"


class SourceArchiveTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.out = self.root / "elsewhere"
        self.dist = self.root / "artifacts"
        (self.out / "soong").mkdir(parents=True)
        self.dist.mkdir()
        self.number = self.out / "soong/build_number.txt"
        self.tag = self.out / "file_name_tag.txt"
        for path in (self.number, self.tag):
            path.write_text("10001\n")
        tool = self.root / "build/soong/soong_ui.bash"
        tool.parent.mkdir(parents=True)
        tool.write_text("""#!/bin/bash
[[ $1 == --dumpvar-mode && $2 == --abs ]] || exit 1
case $3 in
  OUT_DIR) echo "$PWD/elsewhere" ;;
  DIST_DIR) echo "$PWD/artifacts" ;;
  *) exit 1 ;;
esac
""")
        tool.chmod(0o755)
        for product in (PRODUCT, PRODUCT + "_microg"):
            for number in ("10000", "10001", "10002"):
                for kind in ("target_files", "img"):
                    (self.dist / f"{product}-{kind}-{number}.zip").write_bytes(b"archive")

    def select(self, product=PRODUCT, number="10001", expected=PRODUCT, success=False):
        # A failed lookup must clear the results of the last successful build.
        script = "set -eu\n" + HELPER + """
TARGET_PRODUCT=$1
BUILD_NUMBER=$2
archive=previous images=previous dist=previous
if player_archives "$3"; then
  [[ $dist == "$PWD/artifacts" ]] || exit 2
  printf '%s\\n' "$archive" "$images"
else
  [[ -z ${archive+x} && -z ${images+x} && -z ${dist+x} ]] || exit 2
  exit 3
fi
"""
        run = subprocess.run(["bash", "-c", script, "test", product, number, expected],
                             cwd=self.root, capture_output=True, text=True)
        # Distinguish a handled failure from Bash exiting before the else clause.
        self.assertEqual(run.returncode, 0 if success else 3, run.stderr)
        return run.stdout.splitlines()

    def test_multiple_builds_in_a_separate_distribution_directory(self):
        for product in (PRODUCT, PRODUCT + "_microg"):
            with self.subTest(product=product):
                self.assertEqual(self.select(product=product, expected=product, success=True),
                                 [str(self.dist / f"{product}-{kind}-10001.zip") for kind in ("target_files", "img")])

    def test_wrong_product_non_numeric_number_and_stale_build(self):
        self.select(product=PRODUCT + "_microg")
        self.select(number="10000")
        for number in ("", "eng", "123.4"):
            self.number.write_text(number)
            self.tag.write_text(number)
            for kind in ("target_files", "img"):
                (self.dist / f"{PRODUCT}-{kind}-{number}.zip").write_bytes(b"archive")
            self.select(number=number)

    def test_each_stamp_and_archive_is_required(self):
        for path in (self.tag, self.number, self.dist / f"{PRODUCT}-img-10001.zip",
                     self.dist / f"{PRODUCT}-target_files-10001.zip"):
            with self.subTest(path=path):
                before = path.read_bytes()
                try:
                    path.write_bytes(b"10002" if path.suffix == ".txt" else b"")
                    self.select()
                    path.unlink()
                    self.select()
                finally:
                    path.write_bytes(before)
