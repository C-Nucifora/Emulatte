"""Run the engine's folder tests on the Linux CI checkout, including Linux path rules."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


@unittest.skipUnless(sys.platform == "linux" and "RUNNER_TEMP" in os.environ,
                     "needs the Linux CI engine checkout")
class LinuxInstanceTests(unittest.TestCase):
    # Findings 1 to 5 and 8
    def test_instance_changes_on_linux(self):
        engine = Path(os.environ["RUNNER_TEMP"]) / "engine/engine/hvf"
        source = engine / "vmm/src"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            # Keep the engine's locked libc. No hypervisor, devices or build script.
            lock = (engine / "Cargo.lock").read_text()
            version = re.search(r'name = "libc"\nversion = "([^"]+)"', lock)[1]
            (root / "Cargo.toml").write_text(f"""
[package]
name = "instances"
version = "0.1.0"
edition = "2024"
[lib]
path = "lib.rs"
[dependencies]
libc = "={version}"
""")
            shutil.copy(engine / "Cargo.lock", root)
            shutil.copy(Path(__file__).with_name("linux_instances.rs"), root / "lib.rs")
            shutil.copytree(source / "instance", root / "instance")
            for name in ("pause.rs", "sparse.rs", "machine.rs"):
                shutil.copy(source / name, root)
            # Only the scratch copy needs stand-ins for Darwin flags, errno, APFS
            # capability queries and copies. Keep the actual opens and cleanup.
            code = (source / "instance.rs").read_text()
            code = code.replace("const O_CLOFORK: i32 = 0x0800_0000;", "const O_CLOFORK: i32 = 0;")
            code = code.replace("libc::__error()", "libc::__errno_location()")
            code = code.replace("libc::fclonefileat", "crate::copy_file")
            code = re.sub(r"(?ms)^fn clones\(.*?^}", "fn clones(_: &Folder) -> bool { true }", code)
            code = re.sub(r"(?ms)^fn copy_data\(.*?^}", "use crate::copy_data;", code)
            (root / "instance.rs").write_text(code)
            result = subprocess.run(["cargo", "test", "--lib", "--", "updates::replacements::", "updates::seed::"], cwd=root,
                                    env=dict(os.environ, TMPDIR=temp), stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("a_trailing_slash_does_not_turn_a_link_into_an_instance ... ok", result.stdout)
            self.assertIn("a_replacement_is_news_even_if_the_folder_sync_fails ... ok", result.stdout)
