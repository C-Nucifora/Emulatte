# Test download for the Mac setup screen

The [Package workflow](../../../.github/workflows/package.yml) can ask the
mounted app to fetch this folder from the commit under test. The app reads
the manifest, its detached signature and five compressed chunks. The public
key goes into the app before signing. The private test key was discarded.

The nine files contain their own names, zeros or mock verified boot headers.
They cannot start Android. Never use these keys or this URL for a release.

To regenerate the fixture, use a new empty directory outside the checkout.
From the repository root, run the following with `folder` set to that path.

```python
from pathlib import Path
import sys

sys.path.insert(0, "Tests/Android")
from test_release_scripts import image_fixture, image_package, write_download

folder = Path("/path/to/empty/directory")
key = folder / "test.avbpubkey"
key.write_bytes(image_fixture.android_key(seed=b"https-setup", bits=4096))
private = folder / "download.pem"
image_package.keygen(private, folder / "download.pub")
try:
    write_download(folder, private, key)
finally:
    private.unlink()
```

Replace only `chunks/`, `manifest.json` and `manifest.json.sig` with the
contents of `download/`. Copy `download.pub` beside them. Run
`python3 -B -m unittest test_release_scripts.PackageTests.test_https_fixture_uses_this_commit_and_only_synthetic_files`
from [Tests/Android](../../Android).
