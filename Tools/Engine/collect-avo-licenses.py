"""Collect notices from the resolved engine workspace and the local Rust toolchain."""

import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path


TARGET = "aarch64-apple-darwin"
LICENCES = ("LICENSE", "LICENCE", "UNLICENSE", "COPYING")
NOTICES = LICENCES + ("COPYRIGHT", "NOTICE", "AUTHORS", "PATENTS")
SOURCES = (".rs", ".c", ".cc", ".cpp", ".h", ".hpp")
COMMENT = re.compile(rb"(?m)(?:^[ \t]*//[^\n]*\n?)+|^[ \t]*/\*[\s\S]*?\*/")
ATTRIBUTION = re.compile(rb"\bcopyright\b|SPDX-License-Identifier|permission is hereby granted", re.I)
# Without rust-src, there are no source directories to identify in-tree crates.
# Check every other installed target library against the embedded notices.
RUST_IN_TREE = {
    "alloc", "compiler_builtins", "core", "panic_abort", "panic_unwind", "proc_macro",
    "profiler_builtins", "rustc_std_workspace_alloc", "rustc_std_workspace_core",
    "rustc_std_workspace_std", "std", "std_detect", "sysroot", "test", "unwind",
}


def source_notices(path):
    # Rust's libm and mpmc include terms in individual source files.
    data = path.read_bytes()
    if not ATTRIBUTION.search(data):
        return []
    return [block.rstrip() for block in COMMENT.findall(data) if ATTRIBUTION.search(block)]


def copy_notices(source, output, license_file=None):
    source = source.resolve()
    declared = (source / license_file).resolve() if license_file else None
    if declared and (source not in declared.parents or not declared.is_file() or not declared.stat().st_size):
        raise SystemExit(f"Missing declared licence file for {source.name}")
    found = False
    comments = []
    for path in sorted(source.rglob("*")):
        if not path.is_file() or path.is_symlink():
            continue
        name = path.name.upper()
        relative = path.relative_to(source)
        # REUSE names each text after its SPDX identifier, as in LICENSES/MIT.txt.
        licence = name.startswith(LICENCES) or path == declared or "LICENSES" in relative.parts[:-1]
        if licence or name.startswith(NOTICES):
            dest = output / relative
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, dest)
            if licence:
                found |= path.stat().st_size > 0
        elif path.suffix in SOURCES:
            for block in source_notices(path):
                comments.append(str(relative).encode() + b"\n" + block)
    if comments:
        output.mkdir(parents=True, exist_ok=True)
        (output / "source-notices.txt").write_bytes(b"\n\n".join(comments) + b"\n")
    return found


def collect_crates(output):
    # The target filter avoids fetching archives for Windows and WASI. Cargo
    # reports the actual path for both registry and patched dependencies.
    metadata = json.loads(subprocess.check_output([
        "cargo", "metadata", "--frozen", "--format-version=1", "--filter-platform", TARGET,
    ]))
    # Metadata also lists optional crates that only a weak feature mentions, such
    # as smoltcp's defmt. The build downloads them but never compiles them.
    tree = subprocess.check_output([
        "cargo", "tree", "--frozen", "--package=avo-vmm", "--edges=normal,build",
        "--target", TARGET, "--prefix=none", "--format={p}", "--color=never",
    ], text=True)
    selected = {tuple(line.split()[:2]) for line in tree.splitlines() if line}
    unknown = selected - {(p["name"], "v" + p["version"]) for p in metadata["packages"]}
    if not selected or unknown:
        raise SystemExit(f"Cargo's dependency tree does not match its metadata: {sorted(unknown)}")
    entries = []
    for package in metadata["packages"]:
        if package["id"] in metadata["workspace_members"]:
            continue
        if (package["name"], "v" + package["version"]) not in selected:
            continue
        name = f"{package['name']}-{package['version']}"
        source = Path(package["manifest_path"]).parent
        if not copy_notices(source, output / name, package["license_file"]):
            raise SystemExit(f"No licence text found for {name}")
        origin = "crates.io" if package["source"] else "avo/avo-vmm-crates.txt"
        licence = package["license"] or "see licence file"
        entries.append(f"{name}    {licence}    {origin}")
    return sorted(entries)


def rust_report(sysroot, output):
    # Rust's installer uses rust/, while Homebrew moves these files to rustc/.
    docs = (sysroot / "share/doc/rust", sysroot / "share/doc/rustc")
    reports = (d / name for name in ("COPYRIGHT-library.html", "COPYRIGHT.html") for d in docs)
    report = next((p for p in reports if p.is_file() and p.stat().st_size), None)
    if not report:
        raise SystemExit("Missing Rust copyright report. Install the matching Rust toolchain notices.")
    shutil.copyfile(report, output / report.name)
    html = report.read_text(encoding="utf-8")
    for name in ("COPYRIGHT", "LICENSE-MIT", "LICENSE-APACHE"):
        for folder in (sysroot, *docs):
            if (folder / name).is_file() and (folder / name).stat().st_size:
                shutil.copyfile(folder / name, output / name)
                break
    for folder in docs:
        for path in (folder / "licenses").glob("*.txt"):
            if path.stem in html and path.stat().st_size:
                shutil.copyfile(path, output / path.name)
    required = {name for name in ("Unicode-3.0", "LLVM-exception", "BSD-2-Clause") if name in html}
    for name, filename in (("MIT", "LICENSE-MIT"), ("Apache-2.0", "LICENSE-APACHE")):
        if not (output / filename).is_file():
            required.add(name)
    for name in sorted(required):
        if not (output / f"{name}.txt").is_file():
            raise SystemExit(f"Rust toolchain is missing the {name} licence text")

    return report.name, html


def collect_rust(output):
    rustc = os.environ.get("RUSTC") or os.environ.get("CARGO_BUILD_RUSTC") or "rustc"
    sysroot = Path(subprocess.check_output([rustc, "--print", "sysroot"], text=True).strip())
    library = sysroot / "lib/rustlib/src/rust/library"
    output.mkdir()
    (output / "rustc.txt").write_bytes(subprocess.check_output([rustc, "-vV"]))
    report, html = rust_report(sysroot, output)

    # Homebrew can ship an empty dependency section. Use the matching rust-src
    # vendor tree and the target's installed libraries, never the engine's
    # versions of identically named crates such as libc and cfg-if.
    target = sysroot / "lib/rustlib" / TARGET / "lib"
    installed = {p.stem[3:].split("-")[0] for p in target.glob("lib*.rlib")}
    covered = set()
    entries = []
    if library.is_dir():
        for folder in library.iterdir():
            if folder.is_dir() and folder.name != "vendor":
                copy_notices(folder, output / "library" / folder.name)
                covered.add(folder.name.replace("-", "_"))
        for folder in sorted((library / "vendor").glob("*")):
            name = re.split(r"-\d+\.\d+\.\d+", folder.name)[0].replace("-", "_")
            if name in installed and copy_notices(folder, output / "vendor" / folder.name):
                entries.append(folder.name)
                covered.add(name)
        if (library / "Cargo.lock").is_file():
            shutil.copyfile(library / "Cargo.lock", output / "Cargo.lock")
    else:
        covered.update(RUST_IN_TREE)

    # Official distributions can embed the dependency notices in the report
    # without shipping rust-src. A heading or a licence identifier alone is
    # insufficient evidence that the report contains the texts.
    embedded = set()
    for section in re.split(r"(?i)<h[1-3]\b[^>]*>", html)[1:]:
        crate = re.search(r"https://crates\.io/crates/([\w-]+)", section)
        if crate and re.search(r"(?i)<pre\b[^>]*>\s*(?:<code\b[^>]*>\s*)?[^<\s]", section):
            embedded.add(crate[1].replace("-", "_"))
    if not entries and not installed.intersection(embedded):
        raise SystemExit("Rust dependency notices are missing. Install matching rust-src with vendored crates.")
    missing = installed - covered - embedded
    if missing:
        raise SystemExit("Missing Rust dependency notices for " + ", ".join(sorted(missing)))
    if not entries:
        entries.append("No vendored crate sources found. Dependency notices come only from the Rust report.")
    return [report] + entries


def main():
    output = Path(sys.argv[1])
    crates = collect_crates(output / "crates")
    rust = collect_rust(output / "rust")
    lines = [
        "Emulatte avo-vmm licences",
        "",
        "See avo/README.md for Avo's licences, the reconstructed BSD text and local changes.",
        "",
        f"crates/ covers the Cargo dependencies avo-vmm builds with for {TARGET}.",
        *crates,
        "",
        "rust/ contains the Rust copyright report and available source notices.",
        "rust/vendor/ supplements the report when the toolchain supplies crate sources.",
        "These notices cover installed target libraries, including some unused by avo-vmm.",
        *rust,
        "",
        "The source-notices.txt files collect licence and copyright comments from Rust and C sources.",
        "They can quote files in a package that are not compiled into avo-vmm.",
        "This automated collection does not establish clearance for redistribution.",
    ]
    (output / "INDEX.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
