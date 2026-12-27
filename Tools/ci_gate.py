"""Decide whether a work branch needs a workflow's macOS job."""

import os
import subprocess
import sys


CI_EXCLUDED_DIRS = (
    "Android/", "Docs/", "ThirdParty/", "Tools/Engine/",
    "Tests/Android/", "Tests/Acceptance/", "Tests/Compatibility/", "Tests/GuestService/",
    # Android test apps and their Python runners. The guest workflow builds them on Linux.
    "Tests/Lab/", "Tests/Probe/", "Tests/VdmRedaction/",
    ".github/workflows/",
)

CI_EXCEPTIONS = {
    ".github/workflows/ci.yml",
    # EngineClientTests reads the contract from the checkout.
    "Tools/Engine/contract.json",
    # Debug launchers read these notices from the checkout, including the README.
    "ThirdParty/AvoPackages/LICENSE",
    "ThirdParty/AvoPackages/NOTICE",
    "ThirdParty/AvoPackages/README.md",
}

RENDERER = (
    "Tools/Engine/renderer-patches/**",
    "Tools/Engine/moltenvk-patches/**",
    "Tools/Engine/renderer-source.sh",
    "Tools/Engine/build-renderer.sh",
    "Tools/Engine/renderer.sources",
    "Tools/Engine/renderer-licenses.sha256",
)

# Keep the order of on.push.paths. The last matching rule wins.
PATHS = {
    "ui-smoke": (
        "macOS/**", "Runtime/**", "Shared/**", "Package.swift", "Tools/build-macos.sh",
        "Tests/UISmoke/**", "Tests/AccessibilityWindowProbe/**", "Tests/VirtualWindowProbe/**",
        "Tests/SurfaceProbe/**", "Tests/Acceptance/**",
        ".github/workflows/ui-smoke.yml",
    ),
    "engine": (
        "Tools/Engine/**", *("!" + path for path in RENDERER),
        "ThirdParty/**", "!ThirdParty/ANGLE/**", ".github/workflows/engine.yml",
    ),
    "renderer": (*RENDERER, "ThirdParty/ANGLE/**", "Tests/Renderer/**", ".github/workflows/renderer.yml"),
}


def depends_on(workflow, path):
    if workflow == "ci":
        return path in CI_EXCEPTIONS or not (
            path.startswith(CI_EXCLUDED_DIRS)
            or path.lower().endswith((".md", ".markdown"))
        )

    # The engine build reads no documentation from its own tools folder.
    if workflow == "engine" and path.startswith("Tools/Engine/") and path.lower().endswith(
            (".md", ".markdown")):
        return False

    for rule in reversed(PATHS[workflow]):
        pattern = rule.removeprefix("!")
        if pattern.endswith("/**"):
            matches = path.startswith(pattern[:-2])
        else:
            matches = path == pattern
        if matches:
            return not rule.startswith("!")
    return False


def needs_macos(workflow, event, ref):
    if event != "push" or ref == "refs/heads/main" or not ref.startswith("refs/heads/"):
        return True
    if workflow != "ci" and workflow not in PATHS:
        raise ValueError(f"Unknown workflow: {workflow}")

    # Let git failures fail the gate. Only a successful gate can skip macOS.
    base = subprocess.check_output(["git", "merge-base", "origin/main", "HEAD"]).strip()
    # Report both sides of renames. A move out of a watched folder matters too.
    files = subprocess.check_output([
        "git", "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--",
    ])
    return any(depends_on(workflow, os.fsdecode(path)) for path in files.split(b"\0") if path)


if __name__ == "__main__":
    run = needs_macos(sys.argv[1], os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF"])
    print("macos=true" if run else "macos=false")
