"""Exercise the lab-only trace on Linux with the guest host test doubles."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


LAB = Path(__file__).resolve().parent
GUEST = LAB.parents[1] / "Android/GuestService/src"
PLATFORM = LAB.parent / "GuestService/platform"
PACKAGE = Path("org/local/emulatte/guest")


def doubles(root):
    """Add only the clock, logging and framework hooks needed by the lab patches."""
    def source(name, contents):
        file = root / "android" / (name + ".java")
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(contents)

    def extend(name, methods):
        original = (PLATFORM / "android" / (name + ".java")).read_text()
        source(name, original.rsplit("}", 1)[0] + methods + "\n}\n")

    source("os/Build", """package android.os;
        public class Build {
            public static boolean IS_DEBUGGABLE = true;
            public static String TYPE = "userdebug";
        }""")
    source("os/SystemProperties", """package android.os;
        public class SystemProperties {
            public static String get(String name) { return System.getProperty(name, ""); }
        }""")
    extend("os/SystemClock", """
        public static long nanos, samples;
        public static long elapsedRealtimeNanos() { samples++; return ++nanos; }""")
    extend("util/Log", """
        public static final int VERBOSE = 2, DEBUG = 3;
        public static final java.util.List<String> lines = new java.util.ArrayList<>();
        public static boolean debug = true;
        public static boolean isLoggable(String tag, int level) {
            return debug && tag.equals("EmulatteLab") && level == DEBUG;
        }
        public static void d(String tag, String message) { lines.add(message); }""")
    extend("view/accessibility/AccessibilityEvent", """
        public static final int TYPE_VIEW_FOCUSED = 8;
        public long getEventTime() { return 0; }""")
    extend("view/accessibility/AccessibilityNodeInfo", """
        public CharSequence getPackageName() { return "test"; }""")


class ReadProfile(unittest.TestCase):
    def test_standalone_and_hosted_patch_order(self):
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder)
            src = work / "src"
            (src / PACKAGE).mkdir(parents=True)
            for name in ("A11yBridge", "A11yReader", "A11yBudget", "A11ySchedule", "A11yWatch",
                         "TextInputService", "A11yIds", "A11yNode", "A11yRead"):
                shutil.copy(GUEST / PACKAGE / (name + ".java"), src / PACKAGE)
            doubles(src)
            java = shutil.which("javac") and shutil.which("java")
            for stage in ("trace", "marks", "labels"):
                patch = LAB.parent / "Acceptance" / f"lab-{stage}.patch"
                subprocess.run(["git", "apply", "--no-index", "-p3", patch], cwd=work, check=True)
                if java:
                    classes = work / stage
                    subprocess.run(["javac", "--release", "17", "-d", classes, "-sourcepath",
                                    f"{src}:{PLATFORM}:{GUEST}", *sorted((src / PACKAGE).glob("*.java")),
                                    LAB / "ReadProfileTest.java"],
                                   cwd=work, check=True)
                    subprocess.run(["java", "-ea", "-cp", classes,
                                    "org.local.emulatte.guest.ReadProfileTest"], cwd=work, check=True)
            if not java:
                self.skipTest("Patches applied. Running the watch needs a JDK.")


if __name__ == "__main__":
    unittest.main()
