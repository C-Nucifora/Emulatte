# Avo package inspector

APKInspector adapts six files from [nizwar/avo at 9e1f1ba18ef84d55244ca24a3d8de871361ab5b8](https://github.com/nizwar/avo/tree/9e1f1ba18ef84d55244ca24a3d8de871361ab5b8/host/AvoKit/Sources/AvoPackages).
Copyright 2026 Avo contributors. The original [Apache 2.0 licence](LICENSE) and [NOTICE](NOTICE) are reproduced here. The notice describes Avo as a whole. This library uses only the files listed below.

The adapted files live in `Shared/APKInspector` under their original names.

- `PackageInspector.swift` groups loose APKs by package and version, selects splits from bundles, checks guest compatibility and streams each selected APK from its source.
- `PackageError.swift` provides error messages without the AvoKit localisation bundle.
- `ZipArchive.swift` validates ZIP records and paths, streams raw DEFLATE with system zlib and uses anonymous files for compressed nested archives.
- `ByteCursor.swift`, `BinaryXML.swift` and `ResourceTable.swift` validate Android binary structures and resolve package metadata.
