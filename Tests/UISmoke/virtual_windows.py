"""Bring only the synthetic probe to the front on a disposable hosted Mac."""

import os
import subprocess
import sys


def run(driver, binary):
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted"):
        raise RuntimeError("The foreground driver requires a GitHub-hosted runner")
    with subprocess.Popen([binary, "--simulate"], stderr=subprocess.PIPE, text=True) as probe:
        for line in probe.stderr:
            print(line, end="", flush=True)
            if line.rstrip() == "VirtualWindowProbe waiting for foreground":
                subprocess.run([driver, "hid", "focus", str(probe.pid)], check=True)
        if probe.wait():
            raise subprocess.CalledProcessError(probe.returncode, probe.args)


if __name__ == "__main__":
    run(*sys.argv[1:])
