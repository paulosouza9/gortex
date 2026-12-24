#!/bin/bash
# Runs two tests of what a save does to the links between files:
#   - a parked read or write of a field stays a member access, with the change
#     and without it
#   - overlapping saves leave the links of a whole index, 50 times
set -uo pipefail
out=${RUNNER_TEMP:-/tmp}/links failed=0
mkdir -p "$out"
echo "CHECK commits on top of $(git rev-parse HEAD~5):"
git log --format='CHECK   %H %s' HEAD~5..HEAD~1
result() { if [ "$1" = 0 ]; then echo "RESULT $2: passed"; else echo "RESULT $2: FAILED"; failed=1; fi; }
files=$(git diff --name-only HEAD~5 HEAD~1 -- '*.go')
# shellcheck disable=SC2086 # one argument per file
unformatted=$(gofmt -l $files)
[ -z "$unformatted" ]
result $? "format of $(echo "$files" | wc -l) files $unformatted"
go test -c -o "$out/all.test" ./internal/indexer || exit 3
git diff HEAD~3 HEAD~2 -- internal/indexer/incremental_batch.go | git apply -R || exit 2
go test -c -o "$out/without.test" ./internal/indexer || exit 3
git checkout -q HEAD -- internal/indexer/incremental_batch.go
echo "CHECK built after $SECONDS s"
run() { # <build> <times> <tests> <log>
  (cd internal/indexer && "$out/$1.test" -test.run "$3" -test.count "$2" -test.v -test.timeout 80m) > "$out/$4.log" 2>&1
  local code=$?
  echo "CHECK $4: exit $code, $(grep -cE '^--- PASS' "$out/$4.log") passed, $(grep -cE '^--- FAIL' "$out/$4.log") failed, $SECONDS s"
  grep -E '^ +--- FAIL|^panic' "$out/$4.log" | sed -E 's/ \([0-9.]+s\)//' | sort | uniq -c
  if [ $code != 0 ]; then
    grep -vE 'store_sqlite: |^\{|^=== |^ *--- ' "$out/$4.log" | cut -c1-500 | sed -n "1,${5:-70}p"
  fi
  return $code
}
member='^(TestParkedMemberReferenceStaysAMember|TestSavingACalleeLeavesNoDataflowToALostParameter)$'
run all 20 "$member" member-access
result $? 'a parked field access stays one, 20 times'
if run without 2 "$member" member-access-without 40; then result 1 'the same tests fail without the change'; else result 0 'the same tests fail without the change'; fi
overlapping='^TestParkedCatchupsMatchWholeIndex$'
codes=0
for i in 1 2; do
  run all 25 "$overlapping" "overlapping-$i" 120 > "$out/overlapping-$i.summary" 2>&1 &
done
for job in $(jobs -p); do wait "$job" || codes=1; done
cat "$out"/overlapping-?.summary
result $codes 'overlapping saves, 50 times'
echo "CHECK finished after $SECONDS s"
exit $failed
