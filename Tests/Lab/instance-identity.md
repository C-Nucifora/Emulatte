# Check Android instance identifiers

Both current engines use the [seed](../../Tools/Engine/README.md#what-android-can-tell-one-instance-by)
in the instance's `identity` file to generate the serial number, three network
card addresses and a Wi-Fi prefix. All instances share the modem's IMEI.
The Android ID lives on the data disk and stays with a copy.

Start in the repository root. The tests use temporary files and synthetic
data. They leave your instances alone.

## Check the app and simulated engine

Use Python 3.9 or later and Swift on macOS or [Linux](../../Docs/LinuxSwift.md).

```sh
python3 -B -m unittest discover -s Tests/Acceptance -p test_instance_layout.py -k seed -v
python3 -B -m unittest discover -s Tests/Acceptance -p test_engine_contract.py -k adopt -v
swift test --filter 'InstanceOriginTests|IdentityNoticeTests'
```

Check that both Python runs end in `OK` and both Swift suites pass.
On macOS, `swift test --filter DiagnosticsBundleTests` checks that the
report filters out lines with labelled serial numbers.

## Compare the simulator with the engine on Linux

Use a current Rust toolchain and `libcrypto.so.3`. The first command makes
a private folder for the [patched engine source](../../Tools/Engine/README.md#check-the-engine-contract).

```sh
lab=$(mktemp -d)
Tools/Engine/engine-source.sh checkout "$lab/engine"
python3 -B Tests/Acceptance/check_engine.py "$lab/engine"
RUNNER_TEMP="$lab" python3 -B -m unittest -v \
  Tests.Acceptance.test_instance_scenarios Tests.Acceptance.test_linux_instances
```

The source check covers `avo-vmm` and `avo-vmm-dev`. Both list
`instance-identity` in `--features`. Only `avo-vmm` supports in-place updates.
Check that `EngineScenarios`, `SimulatorScenarios` and `LinuxInstanceTests`
all ran without skips. Remove the temporary folder when finished.

## Check the generated values on an Apple silicon Mac

In a [patched engine checkout](../../Tools/Engine/README.md#change-the-engine-source),
select the release or developer variant and run this in `engine/hvf`.

```sh
cargo test --locked -p avo-vmm -- identity::tests::
```

The tests compare identifiers from two fixed seeds and check that the
saved `bootconfig.txt` hides the serial number and Wi-Fi prefix.

## Read the results

The [scenarios](../Acceptance/instance_scenarios.json) label seeds `s1`,
`s2` and so on within each case. Compare labels only within that case.

| Action | Expected result |
| --- | --- |
| Start two new instances | Each gets a different seed. Each `identity` file has mode `0600`, 64 lowercase hex digits and a newline. |
| Restart, update, go back or confirm | The seed stays the same. |
| Choose **Open as Original** | The opened folder keeps its seed, even if another copy still uses it. |
| Choose **Cancel** | The folder stays unchanged. |
| Choose **Open as Copy** | `adopt --copy` removes the copy's seed. Its next start creates another. The source keeps its seed. |
| Start with a missing file | The engine creates a seed without a notice. |
| Start with invalid contents | The engine replaces the seed and sends `identity replaced`. The app keeps the notice until dismissal. |
| Put a link or directory at `identity` | Startup fails and leaves it alone. |

These checks don't read identifiers inside Android. See the [verified Mac runs](../../Docs/FirstRun.md#verified-starts-on-28-december-2026)
for signed updates and APFS copies. Report the revision, failing case and
expected change. Leave out seeds, serial numbers, addresses and raw logs.
