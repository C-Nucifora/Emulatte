#!/usr/bin/env bash
# Run a seeded campaign against the package inspector. See
# Tests/PlayerCoreTests/Packages/RandomCampaignTests.swift.
#
#   Tools/fuzz-inspector.sh xml|table|archive|batch FIRST_SEED CASES LOG_DIR
#
# A crash, trap or limit ends the test process. The script records the seed, saves the input as
# LOG_DIR/TARGET-SEED.bin and goes on with the next one.
set -uo pipefail

target=$1 first=$2 cases=$3 logs=$4
mkdir -p "$logs"
bin=$(swift build --show-bin-path -c release)
runner=("$bin/PlayerCoreTests-test-runner" --testing-library swift-testing --filter RandomCampaignTests)
batch=20000
log=$logs/$target-$first.log
status=$logs/$target-$first.status
seed=$first
last=$((first + cases))
crashes=0
while ((seed < last && crashes < 200)); do
  count=$((last - seed < batch ? last - seed : batch))
  FUZZ_TARGET=$target FUZZ_FROM=$seed FUZZ_COUNT=$count FUZZ_STATUS=$status \
    "${runner[@]}" >"$log.run" 2>&1
  code=$?
  grep -a -E '^FUZZ|Fatal error|Crash|recorded an issue' "$log.run" | head -40 >>"$log"
  if ((code != 0)); then
    bad=$(od -An -tu8 -N8 "$status" | tr -d ' ')
    crashes=$((crashes + 1))
    reason=$(grep -a -m1 -E 'Fatal error|FUZZ limit|error:|signal' "$log.run")
    echo "CRASH seed=$bad exit=$code $reason" >>"$log"
    FUZZ_TARGET=$target FUZZ_FROM=$bad FUZZ_COUNT=1 FUZZ_SAVE=$logs/$target-$bad.bin \
      "${runner[@]}" >/dev/null 2>&1
    seed=$((bad + 1))
  else
    seed=$((seed + count))
  fi
done
echo "END target=$target first=$first reached=$seed crashes=$crashes" >>"$log"
