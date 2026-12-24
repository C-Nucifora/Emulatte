"""What the finding scripts share: the image set, the engine and a verdict."""

import shutil
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "rig"))

import avbrig
import liblp
from avbrig import SECTOR, Super


class Scene:
    def __init__(self, name):
        self.work = avbrig.work_folder()
        self.base = avbrig.Baseline(self.work)
        self.engine = avbrig.Engine(self.work, self.base.key)
        self.root = self.work / "rig" / "findings" / name
        shutil.rmtree(self.root, ignore_errors=True)
        self.bad = 0

    def folder(self, label, **changed):
        """A copy of the signed set with some images replaced."""
        folder = self.base.copy(self.root / label.replace(" ", "-"))
        for name, data in changed.items():
            (folder / f"{name}.img").write_bytes(data)
        return folder

    def layout(self):
        """super with a spare partition of the attacker's bytes after the signed ones."""
        files = self.base.files
        layout = Super([("system_a", files["system"]), ("system_b", files["system_other"])])
        spare = layout.add("spare", b"\xee" * len(files["system_other"]))
        return layout, ("system_b", 1, [(len(files["system_other"]) // SECTOR, 0, spare, 0)])

    def android(self, image):
        """Which bytes Android would map as slot B's system, in words."""
        try:
            _, copy = liblp.metadata(image)
            mapped = liblp.mapped(image, "system_b")
        except liblp.Rejected as why:
            return f"does not start ({why})"
        if mapped is None:
            return f"reads the {copy} table and maps no system_b"
        signed = self.base.files["system_other"]
        whose = "the signed bytes" if mapped == signed else "THE ATTACKER'S BYTES" if set(mapped) == {0xEE} else "other bytes"
        return f"reads the {copy} table and maps {whose}"

    def report(self, label, answer, android=None, bad=None):
        if bad is None:
            bad = answer.startswith(("panic", "hang", "died")) or (answer.startswith("ok ") and android is not None and "signed" not in android and "maps" in android and "no system_b" not in android)
        self.bad += bad
        print(f"{'BAD ' if bad else 'fine'} {label}\n       engine:  {answer[:100]}" + (f"\n       Android: {android}" if android else ""))

    def done(self):
        self.engine.close()
        shutil.rmtree(self.root, ignore_errors=True)
        print("the engine has this finding" if self.bad else "the engine does not have this finding")
        sys.exit(1 if self.bad else 0)
