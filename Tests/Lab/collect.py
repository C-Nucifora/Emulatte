"""Build and collect a commit's standalone APKs outside a clean Linux checkout."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
GRADLE = "gradle-8.11.1"
DIGEST = "f397b287023acdba1e9f6fc5ea72d22dd63669d59ed4a289a29b1a76eee151c6"
APKS = ("EmulatteLab.apk", "EmulattePacingGame.apk", "EmulatteSearch.apk", "EmulatteGuestService-lab.apk",
        "EmulatteProbe.apk", "VdmRedaction.apk", "gate/EmulatteGuestService-vdm.apk")


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def source(commit):
    revision = git("rev-parse", "--verify", "--end-of-options", commit + "^{commit}")
    if revision != git("rev-parse", "HEAD") or git("status", "--porcelain"):
        raise ValueError("Check out the requested commit in a clean tree before building")
    return revision


def fixture(work):
    sdk = Path(os.environ["ANDROID_HOME"])
    tools = sdk / "build-tools/35.0.0"
    if not (tools / "aapt2").is_file() or not (sdk / "platforms/android-35/android.jar").is_file():
        raise ValueError("Install Android SDK platform 35 and build tools 35.0.0")
    archive = work / (GRADLE + "-bin.zip")
    if not archive.exists():
        subprocess.run(["curl", "-fsSL", "https://services.gradle.org/distributions/" + archive.name,
                        "-o", archive], check=True)
    if sha256(archive) != DIGEST:
        raise ValueError(f"Unexpected Gradle distribution hash in {archive}")
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        folder = Path(tmp)
        subprocess.run(["unzip", "-q", archive, "-d", folder], check=True)
        project = folder / "fixture"
        for name in ("settings.gradle", "build.gradle", "gradle.properties"):
            project.mkdir(exist_ok=True)
            shutil.copyfile(HERE / name, project / name)
        for name in ("src", "game/src", "search/src"):
            shutil.copytree(HERE / name, project / name)
        for module in ("game", "search"):
            shutil.copyfile(HERE / module / "build.gradle", project / module / "build.gradle")
        env = dict(os.environ, ANDROID_USER_HOME=str(folder / "android"))
        subprocess.run([folder / GRADLE / "bin/gradle", "--no-daemon", "assembleDebug"],
                       env=env, cwd=project, check=True)
        for module, name, expected in (
            (project, "EmulatteLab.apk", ["package: org.local.emulatte.lab",
                                          "uses-permission: name='android.permission.POST_NOTIFICATIONS'"]),
            (project / "game", "EmulattePacingGame.apk", ["package: org.local.emulatte.lab.game"]),
            (project / "search", "EmulatteSearch.apk", ["package: org.local.emulatte.lab.search"]),
        ):
            apk, = (module / "build/outputs/apk/debug").glob("*.apk")
            subprocess.run([tools / "apksigner", "verify", apk], check=True)
            report = subprocess.check_output([tools / "aapt2", "dump", "permissions", apk], text=True)
            if report.splitlines() != expected:
                raise ValueError(f"Unexpected package or permission in {name}")
            shutil.copyfile(apk, work / name)


def collect(work, revision):
    if (work / "gate/source-commit.txt").read_text().strip() != revision:
        raise ValueError("Guest was built from another revision")
    output = work / ("lab-" + revision)
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        bundle = Path(tmp) / "bundle"
        bundle.mkdir()
        for name in APKS:
            shutil.copyfile(work / name, bundle / Path(name).name)
        (bundle / "source-commit.txt").write_text(revision + "\n")
        (bundle / "README.md").write_text((HERE / "install.md").read_text().replace("@SHA@", revision))
        (bundle / "SHA256SUMS").write_text("".join(
            f"{sha256(path)}  {path.name}\n" for path in sorted(bundle.iterdir())))
        bundle.rename(output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("commit")
    parser.add_argument("work", type=Path)
    args = parser.parse_args()
    revision = source(args.commit)
    work = args.work.resolve()
    if work.is_relative_to(ROOT):
        parser.error("Use a private directory outside the checkout")
    os.umask(0o077)
    work.mkdir(parents=True, exist_ok=True)
    if (work / ("lab-" + revision)).exists():
        parser.error("This commit already has a bundle here. Use a fresh work directory.")
    subprocess.run([sys.executable, "-B", "-m", "unittest", "discover", "-s", HERE], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "Android/Image/remix/check_guest.py", work,
                    "--vdm", "--probe", "--redaction", "--lab"], check=True)
    fixture(work)
    print(collect(work, source(revision)))


if __name__ == "__main__":
    main()
