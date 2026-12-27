#!/usr/bin/env python3
"""Download and verify pinned Android compatibility test packages.

Uses only the Python 3.9+ standard library. Writes only into a caller-supplied
cache directory outside this repository, verifies byte size and SHA-256 on every
file, resumes partial downloads, and never executes downloaded files.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

CHUNK_SIZE = 262144
DEFAULT_MANIFEST = Path(__file__).resolve().parent / "apps.json"
DEFAULT_REPO_ROOT = Path(__file__).resolve().parents[2]
USER_AGENT = "Emulatte-Compat-Fetch/1.0"


class FetchError(Exception):
    """Base error for compatibility corpus downloads."""


class CacheLocationError(FetchError):
    """Raised when the cache directory is inside the repository."""


class VerificationError(FetchError):
    """Raised when a file fails size or SHA-256 verification."""


def ensure_outside_repo(cache_dir: Path, repo_root: Path = DEFAULT_REPO_ROOT) -> Path:
    """Resolve cache_dir and refuse any path inside repo_root."""
    resolved_cache = Path(cache_dir).expanduser().resolve()
    resolved_root = Path(repo_root).expanduser().resolve()
    if resolved_cache == resolved_root or resolved_root in resolved_cache.parents:
        raise CacheLocationError(
            f"Refusing to write inside repository ({resolved_root}): {resolved_cache}"
        )
    return resolved_cache


def load_manifest(manifest_path: Path = DEFAULT_MANIFEST) -> Dict:
    """Load and return the parsed apps.json manifest."""
    with Path(manifest_path).open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict) or not isinstance(data.get("apps"), list):
        raise FetchError(f"Invalid manifest structure: {manifest_path}")
    return data


def select_apps(
    manifest: Dict,
    ids: Optional[Sequence[str]] = None,
    exercises: Optional[Sequence[str]] = None,
    select_all: bool = False,
) -> List[Dict]:
    """Return the chosen subset of app entries in manifest order."""
    apps = manifest["apps"]
    if select_all:
        return list(apps)

    wanted_ids = set(ids or ())
    wanted_exercises = set(exercises or ())
    if not wanted_ids and not wanted_exercises:
        raise FetchError("Specify --all, --apps, or --exercise to choose a subset.")

    known_ids = {entry["id"] for entry in apps}
    unknown = sorted(wanted_ids - known_ids)
    if unknown:
        raise FetchError(f"Unknown app id(s): {', '.join(unknown)}")

    selected = []
    for entry in apps:
        if entry["id"] in wanted_ids or wanted_exercises.intersection(entry.get("exercises", ())):
            selected.append(entry)
    if not selected:
        raise FetchError("No apps matched the requested filter.")
    return selected


def compute_size_and_sha256(path: Path) -> Tuple[int, str]:
    """Return (byte_size, lowercase_sha256_hex) for path."""
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(CHUNK_SIZE)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return size, digest.hexdigest()


def verify_file(path: Path, expected_size: int, expected_sha256: str) -> None:
    """Raise VerificationError if path does not match expected size and SHA-256."""
    actual_size, actual_sha256 = compute_size_and_sha256(path)
    if actual_size != expected_size:
        raise VerificationError(
            f"Size mismatch for {path.name}: expected {expected_size} bytes, got {actual_size}"
        )
    if actual_sha256.lower() != expected_sha256.lower():
        raise VerificationError(
            f"SHA-256 mismatch for {path.name}: expected {expected_sha256}, got {actual_sha256}"
        )


def _require_nonempty_str(obj: Dict, key: str, label: str) -> str:
    if not isinstance(obj, dict):
        raise FetchError(f"Invalid manifest record for {label}")
    val = obj.get(key)
    if not isinstance(val, str) or not val.strip():
        raise FetchError(f"Missing or invalid {key!r} for {label}")
    return val


def _require_positive_int(obj: Dict, key: str, label: str) -> int:
    if not isinstance(obj, dict):
        raise FetchError(f"Invalid manifest record for {label}")
    val = obj.get(key)
    if not isinstance(val, int) or isinstance(val, bool) or val <= 0:
        raise FetchError(f"Missing or invalid {key!r} for {label}")
    return val


def target_filename(entry: Dict) -> str:
    """Return the cache filename for a manifest entry."""
    app_id = _require_nonempty_str(entry, "id", "<entry>")
    fmt_raw = entry.get("format", "apk")
    if not isinstance(fmt_raw, str) or not fmt_raw.lstrip("."):
        raise FetchError(f"Invalid 'format' for {app_id}")
    fmt = fmt_raw.lstrip(".")
    return f"{app_id}.{fmt}"


def validate_obb_name(name: str) -> str:
    """Validate that an expansion filename is a single safe .obb filename."""
    if (
        not isinstance(name, str)
        or len(name) <= 4
        or not name.endswith(".obb")
        or "/" in name
        or "\\" in name
        or any(ord(ch) < 32 or ord(ch) == 127 for ch in name)
        or name in (".", "..")
    ):
        raise FetchError(f"Invalid OBB filename: {name!r}")
    try:
        encoded = name.encode("utf-8")
    except UnicodeEncodeError as exc:
        raise FetchError(f"Invalid OBB filename: {name!r}") from exc
    if len(encoded) > 255:
        raise FetchError(f"Invalid OBB filename: {name!r}")
    return name


def target_obb_filename(entry: Dict) -> Optional[str]:
    """Return the cache filename for an entry's companion OBB, or None."""
    if not isinstance(entry, dict):
        raise FetchError("Invalid manifest entry")
    obb = entry.get("obb")
    if obb is None:
        return None
    if not isinstance(obb, dict) or not isinstance(obb.get("name"), str):
        raise FetchError(f"Invalid OBB entry on {entry.get('id', '<unknown>')}")
    return validate_obb_name(obb["name"])


def _download_with_resume(
    url: str,
    part_path: Path,
    expected_size: int,
    timeout: int = 180,
) -> None:
    """Stream url to part_path, resuming with HTTP Range if partial bytes exist."""
    existing_size = part_path.stat().st_size if part_path.exists() else 0
    if existing_size > expected_size:
        part_path.unlink()
        existing_size = 0
    if existing_size == expected_size and expected_size > 0:
        return

    while True:
        headers = {"User-Agent": USER_AGENT}
        if existing_size > 0:
            headers["Range"] = f"bytes={existing_size}-"
        request = urllib.request.Request(url, headers=headers)
        try:
            response = urllib.request.urlopen(request, timeout=timeout)
            break
        except urllib.error.HTTPError as exc:
            exc.close()
            if exc.code != 416 or existing_size == 0:
                raise FetchError(f"HTTP {exc.code} fetching {url}") from exc
            # A rejected range gets one request without the partial file.
            part_path.unlink(missing_ok=True)
            existing_size = 0
        except urllib.error.URLError as exc:
            raise FetchError(f"Network error fetching {url}: {exc.reason}") from exc

    with response:
        status = getattr(response, "status", response.getcode())
        if existing_size > 0 and status == 206:
            content_range = response.headers.get("Content-Range", "")
            if content_range and not content_range.startswith(f"bytes {existing_size}-"):
                raise FetchError(
                    f"Unexpected Content-Range '{content_range}' for offset {existing_size}"
                )
            mode = "ab"
        else:
            mode = "wb"

        written = existing_size if mode == "ab" else 0
        with part_path.open(mode) as handle:
            while True:
                chunk = response.read(CHUNK_SIZE)
                if not chunk:
                    break
                # Stop before a server that sends too much can fill the disk.
                written += len(chunk)
                if written > expected_size:
                    part_path.unlink()
                    raise FetchError(f"{url} sent more than the declared {expected_size} bytes")
                handle.write(chunk)


def _fetch_verified_file(
    url: str,
    final_path: Path,
    expected_size: int,
    expected_sha256: str,
    timeout: int = 180,
) -> Path:
    """Download and verify one file into final_path, reusing it if already valid."""
    part_path = final_path.parent / f"{final_path.name}.part"
    if final_path.exists():
        verify_file(final_path, expected_size, expected_sha256)
        return final_path

    _download_with_resume(url, part_path, expected_size, timeout=timeout)
    try:
        verify_file(part_path, expected_size, expected_sha256)
    except VerificationError:
        part_path.unlink(missing_ok=True)
        raise

    os.chmod(part_path, 0o644)
    os.replace(part_path, final_path)
    return final_path


def fetch_app(
    entry: Dict,
    cache_dir: Path,
    repo_root: Path = DEFAULT_REPO_ROOT,
    timeout: int = 180,
) -> Path:
    """Download and verify one app entry (and any companion OBB) into cache_dir."""
    resolved_cache = ensure_outside_repo(cache_dir, repo_root=repo_root)
    resolved_cache.mkdir(parents=True, exist_ok=True)

    app_id = _require_nonempty_str(entry, "id", "<entry>")
    url = _require_nonempty_str(entry, "url", app_id)
    size = _require_positive_int(entry, "size", app_id)
    sha256 = _require_nonempty_str(entry, "sha256", app_id).lower()

    final_path = _fetch_verified_file(
        url,
        resolved_cache / target_filename(entry),
        size,
        sha256,
        timeout=timeout,
    )

    obb_name = target_obb_filename(entry)
    if obb_name is not None:
        obb = entry["obb"]
        obb_label = f"{app_id} obb"
        _fetch_verified_file(
            _require_nonempty_str(obb, "url", obb_label),
            resolved_cache / obb_name,
            _require_positive_int(obb, "size", obb_label),
            _require_nonempty_str(obb, "sha256", obb_label).lower(),
            timeout=timeout,
        )

    return final_path


def fetch_subset(
    entries: Iterable[Dict],
    cache_dir: Path,
    repo_root: Path = DEFAULT_REPO_ROOT,
    timeout: int = 180,
) -> List[Path]:
    """Download and verify each selected entry into cache_dir."""
    ensure_outside_repo(cache_dir, repo_root=repo_root)
    results = []
    for entry in entries:
        results.append(fetch_app(entry, cache_dir, repo_root=repo_root, timeout=timeout))
    return results


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Download and verify pinned Android apps from apps.json."
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to apps.json manifest (default: Tests/Compatibility/apps.json).",
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        help="Directory outside the repository where packages are stored.",
    )
    parser.add_argument(
        "--apps",
        help="Comma-separated list of app ids to fetch.",
    )
    parser.add_argument(
        "--exercise",
        action="append",
        dest="exercises",
        help="Fetch apps matching this exercise tag (may be repeated).",
    )
    parser.add_argument(
        "--all",
        action="store_true",
        dest="select_all",
        help="Fetch every entry in the manifest.",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="List matching entries without downloading.",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=180,
        help="Per-request socket timeout in seconds (default: 180).",
    )
    return parser.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    try:
        manifest = load_manifest(args.manifest)
        ids = [item.strip() for item in args.apps.split(",") if item.strip()] if args.apps else None
        if args.list and not (ids or args.exercises or args.select_all):
            selected = list(manifest["apps"])
        else:
            selected = select_apps(
                manifest,
                ids=ids,
                exercises=args.exercises,
                select_all=args.select_all,
            )

        if args.list:
            for entry in selected:
                app_id = _require_nonempty_str(entry, "id", "<entry>")
                total_size = _require_positive_int(entry, "size", app_id)
                if entry.get("obb") is not None:
                    total_size += _require_positive_int(entry["obb"], "size", f"{app_id} obb")
                pkg = _require_nonempty_str(entry, "package_name", app_id)
                ver = _require_nonempty_str(entry, "version", app_id)
                print(f"{app_id}\t{pkg}\t{ver}\t{total_size}")
            return 0

        if not args.cache_dir:
            raise FetchError("--cache-dir is required when downloading.")

        for entry in selected:
            path = fetch_app(entry, args.cache_dir, timeout=args.timeout)
            print(f"verified {entry['id']} -> {path}")
        return 0
    except FetchError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
