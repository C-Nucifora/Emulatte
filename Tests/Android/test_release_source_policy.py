"""Check the player's split SELinux policy in small target-files ZIPs."""

import hashlib
from io import BytesIO
import json
from pathlib import Path
import sys
import unittest
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parents[1] / "Android/Image/release"), str(HERE)]
import source_policy
import source_target
from source_policy_fixture import BINARY, CONTEXTS, EXT, PARTITIONS, compiled, player, stamp


class SourcePolicy(unittest.TestCase):
    def inspect(self, files):
        stream = BytesIO()
        with ZipFile(stream, "w", ZIP_DEFLATED) as archive:
            for path, data in files.items():
                archive.writestr(path, data)
        before = stream.getvalue()
        blockers = []
        with ZipFile(stream) as archive:
            names = source_target.members(archive, blockers)
            report = source_policy.inspect(archive, names, blockers)
        self.assertEqual(stream.getvalue(), before)
        json.dumps(report)
        return report, "\n".join(blockers)

    def test_reports_raw_digests_and_ignores_unused_policy(self):
        files = player()
        files["SYSTEM/etc/selinux/mapping/202504.cil"] = b"(typepermissive old)"
        files["DEBUG_RAMDISK/userdebug_plat_sepolicy.cil"] = b"(typepermissive su)"
        files["SYSTEM/etc/selinux/mapping/202604.compat.cil"] = b"(typealias old_type)\n"
        files["VENDOR/etc/selinux/vendor_sepolicy.cil"] += b'(filecon "(typepermissive su)" any ctx)\n'
        report, errors = self.inspect(files)
        self.assertEqual(errors, "")
        self.assertEqual(report["mappingVersion"], "202604")
        self.assertEqual(report["genfsLabelsVersion"], "202604")
        self.assertEqual(report["precompiledSha256"], hashlib.sha256(files[BINARY]).hexdigest())
        self.assertEqual(report["cilAndMappingSha256"], stamp(files))

    def test_every_input_must_be_regular_and_nonempty(self):
        for path in player():
            with self.subTest(path):
                files = player()
                del files[path]
                self.assertIn(path, self.inspect(files)[1])
        for path in (BINARY, "SYSTEM_EXT/etc/selinux/mapping/202604.cil",
                     "SYSTEM/etc/selinux/mapping/202604.compat.cil"):
            files = player()
            files[path] = b""
            self.assertIn(path, self.inspect(files)[1])
            link = ZipInfo(path)
            link.external_attr = 0o120777 << 16
            del files[path]
            files[link] = b"elsewhere"
            self.assertIn(path, self.inspect(files)[1])

    def test_stale_partition_or_odm_digest_and_matching_stale_copies(self):
        for partition, name in PARTITIONS.items():
            root = partition + "/etc/selinux/"
            suffix = name + "_sepolicy_and_mapping.sha256"
            for path in (root + suffix, BINARY + "." + suffix, root + name + "_sepolicy.cil",
                         root + "mapping/202604.cil"):
                with self.subTest(path):
                    files = player()
                    if path.endswith(".sha256"):
                        files[path] = b"0" * 64 + b"\n"
                    else:
                        files[path] += b"\n"
                    self.assertIn(path, self.inspect(files)[1])

    def test_digest_must_be_one_hex_value(self):
        path = BINARY + ".plat_sepolicy_and_mapping.sha256"
        digest = player()[path].rstrip()
        for data in (b"\n" + digest, digest + b" extra", b"\xff" * 64, digest + b"\n" + digest):
            with self.subTest(data):
                self.assertIn(path, self.inspect({**player(), path: data})[1])
        self.assertEqual(self.inspect({**player(), path: digest})[1], "")

    def test_wrong_platform_or_genfs_version(self):
        for name in ("plat_sepolicy_vers.txt", "genfs_labels_version.txt"):
            path = "VENDOR/etc/selinux/" + name
            files = player()
            files[path] = b"202504\n"
            self.assertIn(path, self.inspect(files)[1])

    def test_permissive_cil_fails_even_with_fresh_digests(self):
        paths = [p for p in player() if p.endswith(".cil")]
        paths += [f"{p}/etc/selinux/mapping/202604.compat.cil" for p in ("SYSTEM", "SYSTEM_EXT")]
        for path in paths:
            with self.subTest(path):
                files = player()
                files[path] = files.get(path, b"") + b"( typepermissive ; debug domain\n  some_debug_app )\n"
                stamp(files)
                errors = self.inspect(files)[1]
                self.assertIn(path, errors)
                self.assertIn("some_debug_app", errors)

    def test_compiled_policy_header_guest_type_and_permissive_bitmap(self):
        for data, problem in ((b"player_guest_app", "header"), (compiled()[:50], "bitmap"),
                              (compiled(b"player_guest_app_userfaultfd"), "player_guest_app"),
                              (compiled(permissive=True), "permissive")):
            with self.subTest(problem):
                _, errors = self.inspect({**player(), BINARY: data})
                self.assertIn(BINARY, errors)
                self.assertIn(problem, errors)

    def test_guest_needs_its_own_declaration_and_vsock_rule(self):
        for old, new in ((b"(type", b";(type"), (b"(allow", b";(allow"), (b"vsock_socket", b"tcp_socket"),
                         (b"listen", b"read"), (b"bind", b""), (b"accept", b""), (b"self", b"other"),
                         (b"listen", b"listen connect")):
            with self.subTest(new):
                files = player()
                files[EXT] = files[EXT].replace(old, new)
                stamp(files)
                self.assertIn(EXT, self.inspect(files)[1])

    def test_listener_permissions_can_span_multiple_allow_rules(self):
        files = player()
        files[EXT] = files[EXT].replace(b"listen", b"")
        files[EXT] += b"(allow player_guest_app self (vsock_socket (listen)))\n"
        stamp(files)
        self.assertEqual(self.inspect(files)[1], "")

    def test_lab_only_guest_rule(self):
        files = player()
        files[EXT] += b"(allow player_guest_app gpu_device (dir (search)))\n"
        stamp(files)
        self.assertIn("gpu_device", self.inspect(files)[1])

    def test_other_inputs_cannot_add_outbound_vsock_to_the_listener(self):
        files = player()
        path = "VENDOR/etc/selinux/vendor_sepolicy.cil"
        files[path] += b"(allow player_guest_app self (vsock_socket (connect)))\n"
        self.assertIn(path, self.inspect(files)[1])

    def test_guest_mapping_must_be_on_one_active_line(self):
        for old, new in ((b"user=", b"# user="), (b"domain=", b"\ndomain="), (b"guest ", b"guest.extra "),
                         (b"true", b"false"), (b"seinfo=platform", b"seinfo=default"),
                         (b"privapp_data_file", b"app_data_file"), (b"levelFrom=all", b"levelFrom=user"),
                         (b"user=", b"user=_app user="),
                         (b"user=", b"isSystemServer=true user="),
                         (b"domain=player_guest_app", b"domain=platform_app # domain=player_guest_app")):
            with self.subTest(new):
                files = player()
                files[CONTEXTS] = files[CONTEXTS].replace(old, new)
                self.assertIn(CONTEXTS, self.inspect(files)[1])

    def test_conflicting_guest_mapping(self):
        files = player()
        files[CONTEXTS] += files[CONTEXTS].replace(b"player_guest_app", b"platform_app")
        self.assertIn(CONTEXTS, self.inspect(files)[1])

    def test_another_package_cannot_share_the_guest_mapping(self):
        files = player()
        files[CONTEXTS] += files[CONTEXTS].replace(b".guest ", b".other ")
        self.assertIn(CONTEXTS, self.inspect(files)[1])


if __name__ == "__main__":
    unittest.main()
