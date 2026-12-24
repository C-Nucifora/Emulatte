"""Mechanical checks for repository Markdown documents.

Run with: python3 -B -m unittest discover -s Tests/Docs
"""

from pathlib import Path
import re
import tempfile
import unittest
from urllib.parse import unquote

REPO_ROOT = Path(__file__).resolve().parents[2]

IGNORED_DIRS = {
    ".git",
    ".build",
    ".swiftpm",
    "build",
    "DerivedData",
    "xcuserdata",
    "__pycache__",
}

# Explicit allow list for backticked paths that begin with a top-level
# repository folder name but refer to Android guest storage or illustrative
# examples rather than files in this checkout.
ALLOWED_NON_REPO_PATHS = {
    "Android/obb/<package>/": (
        "Android guest /sdcard/Android/obb/<package>/ expansion directory, "
        "not a repository path (Android/GuestService/README.md)."
    ),
    "Android/Audio/policy.xml": (
        "Example payload file path in a JSON snippet "
        "(Android/Image/remix/README.md)."
    ),
    "Android/Defaults/res": (
        "Example overlay resource path in a JSON snippet "
        "(Android/Image/remix/README.md)."
    ),
    "Android/Ime": (
        "Example app source path in a JSON snippet "
        "(Android/Image/remix/README.md)."
    ),
    "Android/Ime/grants.xml": (
        "Example allowlist path in a JSON snippet "
        "(Android/Image/remix/README.md)."
    ),
}

# Named mechanical failures present on main are recorded here instead of
# weakening the checks. Empty while all Markdown files pass.
KNOWN_FAILURES = {}

_FENCE_OPEN_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
_ATX_HEADING_RE = re.compile(r"^ {0,3}#{1,6}[ \t]+(.+?)(?:[ \t]+#+[ \t]*)?$")
_SETEXT_UNDERLINE_RE = re.compile(r"^ {0,3}(=+|-+)[ \t]*$")
_INLINE_LINK_RE = re.compile(
    r"!?\[(?:[^\[\]\\]|\\.|\[(?:[^\[\]\\]|\\.)*\])*\]\(([^)\n]+)\)"
)
_REF_DEF_RE = re.compile(r"^ {0,3}\[[^\]]+\]:[ \t]*(?:<([^>\n]+)>|(\S+))")
_SCHEME_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*:")
_LINE_RANGE_RE = re.compile(r"^L(\d+)(?:-L(\d+))?$")
_PATH_LINE_SUFFIX_RE = re.compile(r":\d+(?:-\d+)?$")


def markdown_files(root=REPO_ROOT):
    """Return every Markdown file under root, skipping ignored directories."""
    files = []
    for path in root.rglob("*.md"):
        rel_parts = path.relative_to(root).parts
        if any(part in IGNORED_DIRS for part in rel_parts):
            continue
        if path.is_file():
            files.append(path)
    return sorted(files)


def top_level_dirs(root=REPO_ROOT):
    """Return top-level repository directory names."""
    return sorted(
        p.name for p in root.iterdir()
        if p.is_dir() and p.name not in IGNORED_DIRS
    )


def split_fenced_lines(text):
    """Yield (line_number, line, in_fence) for each line in text."""
    in_fence = False
    fence_char = ""
    fence_len = 0
    for lineno, line in enumerate(text.splitlines(), 1):
        match = _FENCE_OPEN_RE.match(line)
        if not in_fence:
            if match:
                token = match.group(1)
                in_fence = True
                fence_char = token[0]
                fence_len = len(token)
                yield lineno, line, True
                continue
            yield lineno, line, False
        else:
            if (
                match
                and match.group(1)[0] == fence_char
                and len(match.group(1)) >= fence_len
                and line.strip() == fence_char * len(line.strip())
            ):
                in_fence = False
            yield lineno, line, True


def iter_inline_code_spans(line):
    """Yield (start, end, content) for each CommonMark inline code span."""
    i = 0
    n = len(line)
    while i < n:
        if line[i] == "`":
            j = i
            while j < n and line[j] == "`":
                j += 1
            ticks = j - i
            marker = "`" * ticks
            end = line.find(marker, j)
            while end != -1 and (
                (end > 0 and line[end - 1] == "`")
                or (end + ticks < n and line[end + ticks] == "`")
            ):
                end = line.find(marker, end + 1)
            if end != -1:
                yield i, end + ticks, line[j:end]
                i = end + ticks
                continue
            i = j
        else:
            i += 1


def strip_inline_code(line):
    """Replace inline code spans with spaces to keep link scanning accurate."""
    parts = []
    pos = 0
    for start, end, _ in iter_inline_code_spans(line):
        parts.append(line[pos:start])
        parts.append(" " * (end - start))
        pos = end
    parts.append(line[pos:])
    return "".join(parts)


def github_slug(heading_text):
    """Convert a Markdown heading string into its GitHub-style anchor slug."""
    text = heading_text.strip()
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]+>", "", text)
    text = text.replace("`", "")
    text = text.lower()
    # Keep Unicode word characters, spaces, and hyphens; drop other punctuation.
    cleaned = "".join(ch for ch in text if ch.isalnum() or ch in (" ", "-", "_"))
    return cleaned.replace(" ", "-")


def heading_anchors(text):
    """Return the set of valid #fragment slugs for all headings in a Markdown doc."""
    anchors = set()
    counts = {}
    prev_line = ""
    prev_outside = False
    for _, line, in_fence in split_fenced_lines(text):
        if in_fence:
            prev_line = ""
            prev_outside = False
            continue
        heading = None
        atx = _ATX_HEADING_RE.match(line)
        if atx:
            heading = atx.group(1)
        elif (
            prev_outside
            and prev_line.strip()
            and not prev_line.lstrip().startswith(("#", ">", "-", "*", "+", "|"))
            and _SETEXT_UNDERLINE_RE.match(line)
        ):
            heading = prev_line.strip()

        if heading is not None:
            base = github_slug(heading)
            seen = counts.get(base, 0)
            slug = base if seen == 0 else f"{base}-{seen}"
            counts[base] = seen + 1
            anchors.add(slug)
            prev_line = ""
            prev_outside = False
        else:
            prev_line = line
            prev_outside = True
    return anchors


def extract_link_target(raw):
    """Parse the destination out of a Markdown link's (...) body."""
    dest = raw.strip()
    if not dest:
        return ""
    if dest.startswith("<"):
        end = dest.find(">")
        if end != -1:
            return dest[1:end].strip()
    # Drop optional link title after whitespace.
    return dest.split(None, 1)[0]


def extract_links(text):
    """Yield (line_number, destination) for every non-code link in Markdown text."""
    for lineno, line, in_fence in split_fenced_lines(text):
        if in_fence:
            continue
        ref = _REF_DEF_RE.match(line)
        if ref:
            dest = (ref.group(1) or ref.group(2) or "").strip()
            if dest:
                yield lineno, dest
            continue
        clean = strip_inline_code(line)
        for match in _INLINE_LINK_RE.finditer(clean):
            dest = extract_link_target(match.group(1))
            if dest:
                yield lineno, dest


def build_repo_path_regex(dirs):
    """Match paths starting with a top-level repository directory."""
    if not dirs:
        return re.compile(r"(?!)")
    joined = "|".join(re.escape(name) for name in dirs)
    return re.compile(
        r"(?<![A-Za-z0-9_./:-])("
        + f"(?:{joined})"
        + r"/[A-Za-z0-9_.*<>/{}-]+(?:/[A-Za-z0-9_.*<>/{}-]+)*/?(?::\d+(?:-\d+)?)?)"
    )


def extract_backticked_repo_paths(text, dirs):
    """Yield (line_number, raw_path) for repository paths in inline or fenced code."""
    pattern = build_repo_path_regex(dirs)
    for lineno, line, in_fence in split_fenced_lines(text):
        if in_fence:
            for match in pattern.finditer(line):
                yield lineno, match.group(1)
        else:
            for _, _, span in iter_inline_code_spans(line):
                for match in pattern.finditer(span):
                    yield lineno, match.group(1)


def check_relative_links(root=REPO_ROOT):
    """Return a list of (key, message) for broken relative links or anchors."""
    resolved_root = root.resolve()
    anchor_cache = {}
    line_count_cache = {}
    failures = []

    for md_file in markdown_files(root):
        rel_md = md_file.relative_to(root).as_posix()
        text = md_file.read_text(encoding="utf-8")
        for lineno, dest in extract_links(text):
            if _SCHEME_RE.match(dest):
                continue
            path_part, sep, fragment = dest.partition("#")
            path_part = unquote(path_part)
            fragment = unquote(fragment)

            if path_part:
                target = (md_file.parent / path_part).resolve()
            else:
                target = md_file.resolve()

            try:
                target.relative_to(resolved_root)
            except ValueError:
                key = f"link:{rel_md}:{dest}"
                failures.append((key, f"{rel_md}:{lineno}: link escapes repository: {dest}"))
                continue

            if not target.exists():
                key = f"link:{rel_md}:{dest}"
                failures.append((key, f"{rel_md}:{lineno}: broken link target: {dest}"))
                continue

            if sep and fragment:
                if target.is_dir():
                    key = f"anchor:{rel_md}:{dest}"
                    failures.append((key, f"{rel_md}:{lineno}: fragment on directory link: {dest}"))
                elif target.suffix.lower() == ".md":
                    if target not in anchor_cache:
                        anchor_cache[target] = heading_anchors(target.read_text(encoding="utf-8"))
                    if fragment.lower() not in anchor_cache[target]:
                        key = f"anchor:{rel_md}:{dest}"
                        failures.append(
                            (key, f"{rel_md}:{lineno}: missing heading #{fragment} in {target.relative_to(resolved_root).as_posix()}")
                        )
                else:
                    line_match = _LINE_RANGE_RE.match(fragment)
                    if not line_match:
                        key = f"anchor:{rel_md}:{dest}"
                        failures.append(
                            (key, f"{rel_md}:{lineno}: unsupported fragment #{fragment} on non-Markdown file")
                        )
                    else:
                        if target not in line_count_cache:
                            line_count_cache[target] = len(
                                target.read_text(encoding="utf-8", errors="replace").splitlines()
                            )
                        start_line = int(line_match.group(1))
                        end_line = int(line_match.group(2) or start_line)
                        total = line_count_cache[target]
                        if not (1 <= start_line <= end_line <= total):
                            key = f"anchor:{rel_md}:{dest}"
                            failures.append(
                                (key, f"{rel_md}:{lineno}: line range #{fragment} out of bounds (1..{total})")
                            )
    return failures


def check_backticked_paths(root=REPO_ROOT, allow_list=ALLOWED_NON_REPO_PATHS):
    """Return (failures, used_allow_entries) for backticked repository paths."""
    dirs = top_level_dirs(root)
    resolved_root = root.resolve()
    failures = []
    used_allow = set()

    for md_file in markdown_files(root):
        rel_md = md_file.relative_to(root).as_posix()
        text = md_file.read_text(encoding="utf-8")
        for lineno, raw_path in extract_backticked_repo_paths(text, dirs):
            if raw_path in allow_list:
                used_allow.add(raw_path)
                continue
            normalized = _PATH_LINE_SUFFIX_RE.sub("", raw_path).rstrip("/")
            if normalized in allow_list:
                used_allow.add(normalized)
                continue

            if "*" in normalized:
                matches = [
                    p for p in root.glob(normalized)
                    if resolved_root in p.resolve().parents or p.resolve() == resolved_root
                ]
                if not matches:
                    key = f"path:{rel_md}:{raw_path}"
                    failures.append((key, f"{rel_md}:{lineno}: glob matches no files: `{raw_path}`"))
            else:
                target = (root / normalized).resolve()
                try:
                    target.relative_to(resolved_root)
                    exists = target.exists()
                except ValueError:
                    exists = False
                if not exists:
                    key = f"path:{rel_md}:{raw_path}"
                    failures.append((key, f"{rel_md}:{lineno}: missing repository path: `{raw_path}`"))

    return failures, used_allow


class DocsMechanicalTests(unittest.TestCase):
    def test_relative_links_and_anchors(self):
        failures = check_relative_links(REPO_ROOT)
        unexpected = [msg for key, msg in failures if key not in KNOWN_FAILURES]
        self.assertEqual(unexpected, [], "\n".join(unexpected))

    def test_backticked_repository_paths(self):
        failures, used_allow = check_backticked_paths(REPO_ROOT, ALLOWED_NON_REPO_PATHS)
        unexpected = [msg for key, msg in failures if key not in KNOWN_FAILURES]
        self.assertEqual(unexpected, [], "\n".join(unexpected))

        # Keep the explicit allow list minimal and reasoned.
        for entry, reason in ALLOWED_NON_REPO_PATHS.items():
            self.assertTrue(reason.strip(), f"Allow-list entry needs a reason: {entry}")
        unused = sorted(set(ALLOWED_NON_REPO_PATHS) - used_allow)
        self.assertEqual(unused, [], f"Unused entries in ALLOWED_NON_REPO_PATHS: {unused}")

    def test_known_failures_are_still_reproduced(self):
        link_keys = {key for key, _ in check_relative_links(REPO_ROOT)}
        path_keys = {key for key, _ in check_backticked_paths(REPO_ROOT, ALLOWED_NON_REPO_PATHS)[0]}
        active = link_keys | path_keys
        stale = sorted(set(KNOWN_FAILURES) - active)
        self.assertEqual(stale, [], f"Remove fixed entries from KNOWN_FAILURES: {stale}")


class DocsCheckerUnitTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "Docs").mkdir()
        (self.root / "Tools").mkdir()
        (self.root / "Tools" / "build.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        (self.root / "Tools" / "alpha.py").write_text("print(1)\n", encoding="utf-8")

    def test_catches_broken_link_and_missing_heading(self):
        (self.root / "Docs" / "target.md").write_text(
            "# Overview\n\n## Setup & Run\n\n## Setup & Run\n", encoding="utf-8"
        )
        (self.root / "Docs" / "index.md").write_text(
            "[ok](target.md#setup--run)\n"
            "[ok-dup](target.md#setup--run-1)\n"
            "[bad-anchor](target.md#missing)\n"
            "[bad-file](nope.md)\n"
            "`[ignored](nope.md)`\n"
            "```md\n[ignored-fence](nope.md)\n```\n",
            encoding="utf-8",
        )
        failures = check_relative_links(self.root)
        keys = [key for key, _ in failures]
        self.assertEqual(
            keys,
            [
                "anchor:Docs/index.md:target.md#missing",
                "link:Docs/index.md:nope.md",
            ],
        )

    def test_catches_missing_backticked_repo_path_and_respects_allow_list(self):
        (self.root / "Docs" / "guide.md").write_text(
            "Run `Tools/build.sh` or `Tools/*.py`.\n"
            "Bad: `Tools/missing.sh` and `Tools/none*.py`.\n"
            "Example: `Tools/example.sh`.\n"
            "```sh\nTools/missing_fenced.sh\n```\n",
            encoding="utf-8",
        )
        failures, used = check_backticked_paths(
            self.root, allow_list={"Tools/example.sh": "example"}
        )
        self.assertEqual(used, {"Tools/example.sh"})
        keys = [key for key, _ in failures]
        self.assertEqual(
            keys,
            [
                "path:Docs/guide.md:Tools/missing.sh",
                "path:Docs/guide.md:Tools/none*.py",
                "path:Docs/guide.md:Tools/missing_fenced.sh",
            ],
        )


if __name__ == "__main__":
    unittest.main()
