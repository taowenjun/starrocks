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
# No source overlay: validate the exact PR tree with the native CMake link rules.
git diff --binary > /evidence/build-overlay.patch
test ! -s /evidence/build-overlay.patch
git diff --check
set +e
./run-be-ut.sh --without-paimon-cpp --without-java-ext \
 --build-target connector_hive_test --module connector_hive_test \
 --gtest_filter '*' -j 2 2>&1 | tee /evidence/be.log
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
new=[c for c in cases if c.get('classname')=='HiveConnectorTest' and c.get('name')=='partition_topn_budget_is_range_local']
if len(new)!=1 or new[0] in fail or new[0] in skip:raise SystemExit('New TopN case not passed')
report={'target_sha':os.environ['TARGET_SHA'],'selected':len(cases),'failed':len(fail),'skipped':[c.get('classname','')+'.'+c.get('name','') for c in skip],'passed':len(cases)-len(fail)-len(skip),'new_topn_test_passed':True,'scope':'Full target at the exact PR SHA, using lld without a source overlay. S3 cases excluded by the repository runner.'}
Path('/evidence/result.json').write_text(json.dumps(report,indent=2))
print(json.dumps(report,indent=2))
if fail:raise SystemExit('Test failures')
PY
