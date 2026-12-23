#!/usr/bin/env bash
set -eo pipefail
umask 022
cd /workspace/source
export STARROCKS_HOME=$PWD
export STARROCKS_THIRDPARTY=${STARROCKS_THIRDPARTY:-/var/local/thirdparty}
export BUILD_TYPE=Release
export PARALLEL=2
export GTEST_COLOR=no
export GTEST_OPTIONS=--gtest_output=xml:/evidence/connector_hive_test.xml
# Use the same linker in the smoke check and the StarRocks CMake build.
export STARROCKS_LINKER=lld
# BFD-specific memory flags and an outer archive group are unnecessary for lld.
unset STARROCKS_CXX_LINKER_FLAGS
unset GTEST_FILTER GTEST_SHARD_INDEX GTEST_TOTAL_SHARDS
printf '%s\n' "$TARGET_SHA" > /evidence/target-sha.txt
git config --global --add safe.directory "$PWD"
test "$(git rev-parse HEAD)" = "$TARGET_SHA"
git status --porcelain > /evidence/status-before.txt
test ! -s /evidence/status-before.txt
ls -lh "$STARROCKS_THIRDPARTY/installed/lib/libcctz.a"
# Fail early if the selected linker cannot resolve backward archive references.
# Keep every smoke-check input and its log with the build evidence.
smoke=/evidence/linker-smoke
mkdir -p "$smoke"
printf '%s\n' 'int helper() { return 7; }' > "$smoke/provider.cpp"
printf '%s\n' 'extern int helper(); int value() { return helper(); }' > "$smoke/consumer.cpp"
printf '%s\n' 'extern int value(); int main() { return value() == 7 ? 0 : 1; }' > "$smoke/main.cpp"
cxx="${CXX:-g++}"
archiver="${AR:-ar}"
(
    set -x
    "$cxx" --version
    "$cxx" -c "$smoke/provider.cpp" -o "$smoke/provider.o"
    "$cxx" -c "$smoke/consumer.cpp" -o "$smoke/consumer.o"
    "$cxx" -c "$smoke/main.cpp" -o "$smoke/main.o"
    "$archiver" rcs "$smoke/libprovider.a" "$smoke/provider.o"
    "$archiver" rcs "$smoke/libconsumer.a" "$smoke/consumer.o"
    "$cxx" -fuse-ld="$STARROCKS_LINKER" -Wl,-v "$smoke/main.o" \
        -Wl,--start-group "$smoke/libprovider.a" -Wl,--end-group \
        "$smoke/libconsumer.a" -o "$smoke/check"
    "$smoke/check"
) 2>&1 | tee /evidence/linker-smoke.log
# Test-only overlay: friend access and six real DataSource regression cases.
python3 /control/apply.py
git diff --binary > /evidence/build-overlay.patch
git diff --check
python3 - <<'PY_CHECK'
import subprocess
actual=set(subprocess.check_output(['git','diff','--name-only'],text=True).splitlines())
assert actual=={'be/src/connector/hive/hive_connector.h','be/test/connector/hive/hive_connector_test.cpp'}, actual
PY_CHECK
mkdir -p /evidence/local-wire
cp /control/WireCompatibility.java /control/wire-result.json /control/schema-delta.patch /evidence/local-wire/
set +e
./run-be-ut.sh --without-paimon-cpp --without-java-ext \
 --build-target connector_hive_test --module connector_hive_test \
 --gtest_filter 'HivePartitionTopNCompatibilityTest.*' -j 2 2>&1 | tee /evidence/be.log
rc=${PIPESTATUS[0]}
set -e
printf '%s\n' "$rc" > /evidence/exit-code.txt
if [[ $rc != 0 ]]; then exit "$rc"; fi
python3 - <<'PY'
from pathlib import Path
import xml.etree.ElementTree as ET,json,os
p=Path('/evidence/connector_hive_test.xml')
if not p.is_file():raise SystemExit('No XML. Test discovery did not prove execution.')
root=ET.parse(str(p)).getroot()
cases=root.findall('.//testcase')
if not cases:raise SystemExit('No test cases')
fail=[c for c in cases if c.find('failure') is not None or c.find('error') is not None]
skip=[c for c in cases if c.find('skipped') is not None or c.get('status')=='notrun' or c.get('result') in ('skipped','suppressed')]
expected={
'sibling_sources_keep_independent_budgets',
'child_after_exhausted_parent_starts_fresh',
'underfilled_sibling_does_not_limit_other_source',
'empty_batches_do_not_spend_budget_or_force_extra_reads',
'absent_or_disabled_budget_keeps_untrimmed_batches',
'split_open_applies_offsets_and_keeps_partition_identity',
}
assert len(cases)==6 and {c.get('name') for c in cases}==expected
assert all(c.get('classname')=='HivePartitionTopNCompatibilityTest' for c in cases)
if fail or skip:raise SystemExit('Every targeted test must execute and pass')
report={'target_sha':os.environ['TARGET_SHA'],'selected':len(cases),'failed':len(fail),'skipped':len(skip),'passed':len(cases),'scope':'Real HiveDataSource get_next with a deterministic scanner and the real open split-offset path. Recorded fork-only friend/test overlay; not a mixed-cluster rollout or actual ORC/Parquet split-reader integration.'}
Path('/evidence/result.json').write_text(json.dumps(report,indent=2))
print(json.dumps(report,indent=2))
if fail:raise SystemExit('Test failures')
PY
