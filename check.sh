#!/bin/bash
# Checks that an edit which runs in between the chunks of a full pass, and the
# rest of that pass, use no names from before the edit: the two new tests on
# this commit, on the commit before it and on the last release.
set -uo pipefail
out=${RUNNER_TEMP:-/tmp}/names failed=0
mkdir -p "$out"
echo "CHECK $(git log -1 --format='%H %s' HEAD~1), against $(git log -1 --format='%H %s' HEAD~2)"
result() { if [ "$1" = 0 ]; then echo "RESULT $2: passed"; else echo "RESULT $2: FAILED"; failed=1; fi; }
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
packages() { # <name> <package...>: with the race detector
  local name=$1 code began=$SECONDS
  shift
  go test "${race[@]}" -count=1 -timeout 60m "$@" -v > "$out/$name.log" 2>&1
  code=$?
  echo "CHECK $name: $(grep -c '^--- PASS' "$out/$name.log") passed, $(grep -c '^--- FAIL' "$out/$name.log") failed, $(grep -c '^--- SKIP' "$out/$name.log") skipped, $((SECONDS - began)) s"
  result $code "$name"
  if [ $code != 0 ]; then grep -E '_test.go:[0-9]+:|--- FAIL|^(FAIL|panic:|fatal error:)|DATA RACE' "$out/$name.log" | head -120 | cut -c1-600 | sed 's/^/CHECK   /'; fi
}
new='^(TestFullPassForgetsNamesAfterAnInterleavedEdit|TestInterleavedMoveIsReadAgain)$'
go test "${race[@]}" -count=20 -run "$new" ./internal/resolver > "$out/new.log" 2>&1
result $? "the new tests, 20 times"
grep -vE '^ok' "$out/new.log" | cut -c1-400 | head -60
for earlier in "$(git rev-parse HEAD~2)" v0.64.14; do
  git worktree add -q --detach "$out/earlier" "$earlier" || exit 2
  cp internal/resolver/interleaved_edit_names_test.go "$out/earlier/internal/resolver/"
  (cd "$out/earlier" && go test -v -count=3 -run "$new" ./internal/resolver) > "$out/earlier.log" 2>&1
  echo "CHECK the new tests on $earlier, 3 times:"
  grep -E '^ *--- |build failed|undefined' "$out/earlier.log" | sed -E 's/ \([0-9.]+s\)//' | sort | uniq -c | sed 's/^/CHECK /'
  grep -E 'actual|expected|does not contain|Error:' "$out/earlier.log" | sort | uniq -c | cut -c1-300 | head -12
  git worktree remove --force "$out/earlier"
done
# The names that are put away come back after the edit: without emptying them
# the pass has to fail the tests.
sed -i '/^\tp\.resolver\.hotCache\.flush()$/d' internal/resolver/resolve_all_pending.go
echo "CHECK without emptying them, $(git diff --shortstat | xargs):"
go test -v -count=3 -run "$new" ./internal/resolver > "$out/kept.log" 2>&1
[ $? != 0 ] && grep -q -- '--- FAIL: TestInterleavedMoveIsReadAgain' "$out/kept.log"
result $? 'the tests fail when the kept names are not emptied'
grep -E '^ *--- |build failed' "$out/kept.log" | sed -E 's/ \([0-9.]+s\)//' | sort | uniq -c | sed 's/^/CHECK /'
git checkout -q HEAD -- internal/resolver/resolve_all_pending.go
changed=$(git diff --name-only HEAD~2 HEAD~1 -- '*.go')
# shellcheck disable=SC2086 # one argument per file
unformatted=$(gofmt -d $changed)
[ -z "$unformatted" ]
result $? "format of $(echo "$changed" | wc -w) files"
echo "$unformatted" | head -40
go vet ./internal/resolver/...
result $? vet
packages resolver ./internal/resolver/...
lint=golangci-lint-2.14.0-linux-amd64
curl -sSfL "https://github.com/golangci/golangci-lint/releases/download/v2.14.0/$lint.tar.gz" | tar -xz -C "$out"
"$out/$lint/golangci-lint" run --timeout=20m ./internal/resolver/... > "$out/lint.log" 2>&1
result $? lint
tail -20 "$out/lint.log" | cut -c1-400
echo "CHECK finished after $SECONDS s"
exit $failed
