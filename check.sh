#!/usr/bin/env bash
# A combined branch: does everything still compile together, and do the tables
# and version numbers that several changes touch still fit?
# The full test suite runs in the pull request itself.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
bad=0
step() {
	local name=$1 log start=$SECONDS code
	shift
	log=$(mktemp)
	"$@" > "$log" 2>&1
	code=$?
	if [ $code = 0 ]; then
		echo "RESULT ok   $name ($((SECONDS - start)) s)"
	else
		echo "RESULT BAD  $name: exit $code ($((SECONDS - start)) s)"
		head -n 300 "$log"
		bad=1
	fi
}
formatted() {
	local base files out
	git fetch -q --no-tags origin main || return 2
	base=$(git merge-base HEAD^ FETCH_HEAD) || return 2
	files=$(git diff --name-only --diff-filter=d "$base" HEAD^ -- '*.go' | grep -v '/testdata/')
	echo "$(printf '%s\n' "$files" | grep -c .) changed Go files"
	[ -z "$files" ] && return 0
	out=$(printf '%s\n' "$files" | xargs gofmt -l) || return 1
	[ -z "$out" ] || { echo "not formatted:"; echo "$out"; return 1; }
}
tests() {
	local package=$1 pattern=$2 log
	log=$(mktemp)
	go test "${flags[@]}" -count=1 -v -run "$pattern" "$package" > "$log" 2>&1
	local code=$? passed
	passed=$(grep -c '^--- PASS' "$log")
	grep -E '^--- |^ok|^FAIL' "$log" >&2
	if [ $code != 0 ] || [ "$passed" = 0 ]; then
		echo "RESULT BAD  $package $pattern: exit $code, $passed passed"
		grep -vE '^=== ' "$log" | head -n 200
		bad=1
	else
		echo "RESULT ok   $package $pattern: $passed passed"
	fi
}
git log -1 --format='tested commit %H %s' HEAD^
step 'every package loads (go list -test)' bash -c 'go list -test ./... > /dev/null'
step 'formatting' formatted
step 'go vet of all packages' go vet "${flags[@]}" ./...
for half in 1 2; do
	step "go vet of internal/indexer, half $half" go vet "${flags[@]}" -tags "gortex_indexer_sharded gortex_indexer_shard$half" ./internal/indexer
done
tests ./internal/resolver '^TestResolverVersionIsPinned$'
tests ./internal/mcp '^(TestClosedTools.*|TestContractCoreCapabilityTable.*)$'
tests ./internal/indexer '^TestDeltaWriterCapabilityChecklistIsComplete$'
# The tests of the changes in this branch.
tests ./cmd/gortex '^(TestLaunchdReload.*|TestRunTrack.*|TestAgentsRenderGolden)$'
tests ./internal/mcp '^(TestAcquireAnalyzeAdmission.*|TestAbandonedExpensiveAnalysis.*|TestAnalysisBusyReply.*|TestExpensiveAnalyze.*|TestCancelledHolder.*|TestDeadCodeWorkspace.*|TestAnalyzeDeadCode.*|TestLocalizationInProgress.*|TestResolveFilePath.*|TestArgRead.*)$'
tests ./internal/graph/store_sqlite '^(TestHotspotPreparationReads.*|TestWholeStoreScans.*)$'
tests ./internal/indexer '^TestFold.*$'
tests ./internal/hooks 'Antigravity'
tests ./internal/agents/antigravity '.'
tests ./bench/load '^TestEditConsumer.*$'
[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
exit $bad
