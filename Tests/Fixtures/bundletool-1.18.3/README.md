# Emulatte APK set fixtures

These six archives came from [Google bundletool 1.18.3](https://github.com/google/bundletool/releases/tag/1.18.3). All use the self-authored package `org.example.emulatte.fixture`, version code 1, minimum API 23 and target API 35. Each APK declares `android:hasCode="false"`. No APK contains DEX, native code or a launcher. All tests used offline Linux tools. No app was installed or run.

## Compare the CLI with bundletool

Check the six archives with `shasum -a 256 -c SHA256SUMS` on the Mac or `sha256sum -c SHA256SUMS` on Linux. The untouched archive members and their hashes are in `expected.json`. Each `extractions` row refers to one entry in `specs`. The optional `modules` field records an explicit `--modules` argument. The `selected` list uses full paths in the archive, in the order of bundletool's extraction metadata. Compare the selected files as a set.

The English reference uses API 35, arm64-v8a, density 420 and en-US. Every successful case includes exactly one base master. Bundletool selected `splits/base-master.apk` on APIs 23, 24 and 31 and `splits/base-master_2.apk` on APIs 32 and 35. It rejected API 22 in every set. The two variants have minima of 23 and 32. Both base APK descriptions have an APK-level minimum of 23. The binary manifests carry the effective minimum of each variant.

| Archive | Additional files selected at API 35 |
| --- | --- |
| `control.apks` | English selects the base alone. French adds `splits/base-fr_2.apk` with split ID `config.fr`. API 31 French uses `splits/base-fr.apk`. |
| `install-time.apks` | `asset-slices/tea-master.apk`, even with `--modules=base`. The payload is `assets/leaf.txt` with four bytes `74 65 61 0a`. |
| `on-demand.apks` | Default and `--modules=base` skip tea. Both `--modules=tea` and `--modules=_ALL_` add `asset-slices/tea-master.apk`. |
| `fast-follow.apks` | The same extraction choices as on-demand. The table of contents records `FAST_FOLLOW`. |
| `texture.apks` | Tea master and one texture slice. The ASTC extension selects `tea-astc.apk`. No extension or ETC1 alone selects `tea-other_tcf.apk`. Both slices expose `assets/textures/leaf.txt`. |
| `tier.apks` | Tea master and `tea-tier_0.apk` by default. Device tier 1 selects `tea-tier_1.apk` alongside the master. Each slice retains its `assets/images#tier_N/leaf.txt` path. |

All tea APKs live in `asset-slices/`. The master has split ID `tea` and `android:isFeatureSplit="true"`. An install-time master carries `versionCode="1"` and targets minimum API 21. On-demand and fast-follow masters carry `versionName="1"` without a version code. Their APK targeting is empty. Targeted configuration splits have `configForSplit="tea"`. Tier zero appears as a present, empty protobuf wrapper. These are observations of the Google tools. Emulatte's behavior on unsupported targeting needs a separate CLI check.

## Provenance and checks

- [Official JAR](https://github.com/google/bundletool/releases/download/1.18.3/bundletool-all-1.18.3.jar), 32,520,401 bytes, [release asset 329035725](https://api.github.com/repos/google/bundletool/releases/assets/329035725). The SHA-256 in the recipe matches the release metadata. The included Linux AAPT2 reports 2.19-9193536 and hashes to `f2652fdbfcec58657ab718b28abf6b6d7ac90d61a8298341d86c8d837a6d7e98`.
- [Pinned protobuf schemas](https://github.com/google/bundletool/tree/586a43a450712a1067f3d92cf7574dee68226302/src/main/proto). The four bundletool schemas used to decode `toc.pb` matched the JAR's copies byte for byte. Host `protoc` 3.12.4 decoded and re-encoded all six tables identically.
- [Eclipse Temurin JRE 17.0.21.1+2 for Linux x64](https://github.com/adoptium/temurin17-binaries/releases/download/jdk-17.0.21.1%2B2/OpenJDK17U-jre_x64_linux_hotspot_17.0.21.1_2.tar.gz), SHA-256 `5a092a0bc21de4c3d855480edd7945be9cfe157b38cdb84dac280511893bb009`. Both the release metadata and published checksum matched.
- All six bundles passed `validate`. A separate binary XML reader agreed with `aapt2 dump xmltree` on all 23 manifests. ZIP integrity, entry names, payloads, delivery types and targeting matched. Google apksig verified every enclosed APK under one disposable certificate. `expected.json` records the certificate digest and signature schemes verified for each APK.
- Forty offline `extract-apks` runs returned 77 files, all byte-identical to the matching entries. Six more runs rejected API 22. Rebuilding with the same disposable key produced identical AABs and APK sets. A fresh key reproduced each AAB, table of contents, manifest and resource payload. Signing changed the archive hashes. Both private keys were deleted.

## Rebuild on Linux x86-64

Start Bash in a fresh private directory with `inputs.json`, `expected.json` and the official JAR. The recipe uses Java 17, keytool, OpenSSL, unzip, Python 3 and jq. No Android SDK is needed. The base64 values in `inputs.json` contain the original module entries, including AAPT2 protobuf manifests, resource tables and plain text assets. The control has a default string "Tea" and a French translation "Thé". The other modules use the same base manifest and an empty resource package. The optional JSON configurations select texture compression or device tier.

```bash
set -eu
umask 077
mkdir home tmp
export HOME="$PWD/home" TMPDIR="$PWD/tmp"
jar=bundletool-all-1.18.3.jar
echo 'a099cfa1543f55593bc2ed16a70a7c67fe54b1747bb7301f37fdfd6d91028e29  bundletool-all-1.18.3.jar' | sha256sum -c -
unzip -p "$jar" linux/aapt2 > aapt2
chmod 700 aapt2
bundletool() {
  java -XX:-UsePerfData -Duser.home="$HOME" -Djava.io.tmpdir="$TMPDIR" -jar "$jar" "$@"
}
bundletool version
python3 -IB - <<'PY'
import base64, json, pathlib, zipfile
for name, source in json.loads(pathlib.Path("inputs.json").read_text()).items():
    out = pathlib.Path("rebuilt") / name
    out.mkdir(parents=True)
    for module, files in source["modules"].items():
        with zipfile.ZipFile(out / (module + ".zip"), "w") as z:
            for path, data in files.items():
                z.writestr(path, base64.b64decode(data, validate=True))
    if "config" in source:
        (out / "config.json").write_text(json.dumps(source["config"]))
PY
trap 'rm -f -- fixture.p12 test.pass' EXIT
openssl rand -hex 32 > test.pass
keytool -J-XX:-UsePerfData -J-Duser.home="$HOME" -J-Djava.io.tmpdir="$TMPDIR" \
  -genkeypair -keystore fixture.p12 -storepass:file test.pass -storetype PKCS12 \
  -alias fixtures -keyalg RSA -keysize 2048 -validity 90 \
  -dname 'CN=Disposable Android bundletool fixture' -noprompt
for d in rebuilt/*; do
  modules="$d/base.zip"
  if [ -f "$d/tea.zip" ]; then modules="$modules,$d/tea.zip"; fi
  config=()
  if [ -f "$d/config.json" ]; then config=("--config=$d/config.json"); fi
  bundletool build-bundle --modules="$modules" --output="$d/app.aab" "${config[@]}"
  bundletool validate --bundle="$d/app.aab"
  bundletool build-apks --bundle="$d/app.aab" --output="$d/app.apks" \
    --aapt2="$PWD/aapt2" --ks=fixture.p12 --ks-key-alias=fixtures \
    --ks-pass=file:test.pass --key-pass=file:test.pass
done
jq '.specs.en' expected.json > en.json
mkdir selected
bundletool extract-apks --apks=rebuilt/install-time/app.apks --device-spec=en.json \
  --output-dir=selected --include-metadata
cat selected/metadata.json
```

To repeat another extraction, substitute a spec from `expected.json`, its archive and any recorded module argument. Use a fresh output directory for each case.
