#!/bin/bash
# Checks the branch that binds Go method calls by their receiver's type, merged
# with main. A test that fails is repeated here and on main.
#   part 1: imports, format, vet, lint, resolver, parser and graph tests
#   part 2: indexer tests around calls, saves and links
#   part 3: tool tests around callers, usages and dependencies
set -uo pipefail
main_commit=a2ad7d6683e7683f98774c73d5997eb44a8855c4
part=${PART:-1} out=${RUNNER_TEMP:-/tmp}/merge failed=0
mkdir -p "$out"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
echo "CHECK part $part of $(git log -1 --format='%H %s' HEAD~1)"
echo "CHECK $(git rev-list --count $main_commit..HEAD~1) commits not on main $main_commit"

result() { if [ "$1" = 0 ]; then echo "RESULT $2: passed"; else echo "RESULT $2: FAILED"; failed=1; fi; }

packages() { # <name> <package...>: with the race detector
  local name=$1 code began=$SECONDS
  shift
  go test "${race[@]}" -count=1 -timeout 60m "$@" -v > "$out/$name.log" 2>&1
  code=$?
  echo "CHECK $name: $(grep -c '^--- PASS' "$out/$name.log") passed, $(grep -c '^--- FAIL' "$out/$name.log") failed, $(grep -c '^--- SKIP' "$out/$name.log") skipped, $((SECONDS - began)) s"
  result $code "$name"
  if [ $code != 0 ]; then grep -E '_test.go:[0-9]+:|--- FAIL|^(FAIL|panic:|fatal error:)|DATA RACE' "$out/$name.log" | head -120 | cut -c1-600 | sed 's/^/CHECK   /'; fi
}

batch() { # <program> <file with test names> <times>: one process with a home of its own
  local home=$2.home
  mkdir -p "$home/tmp"
  env HOME="$home" TMPDIR="$home/tmp" XDG_CONFIG_HOME="$home/.config" XDG_CACHE_HOME="$home/.cache" XDG_DATA_HOME="$home/.local/share" \
    "$1" -test.run "^($(paste -sd'|' "$2"))\$" -test.count "$3" -test.timeout 40m -test.v > "$2.log" 2>&1
  echo $? > "$2.code"
  rm -rf "$home"
}
export -f batch

suite() { # <name> <folder> <tests, a pattern> [build flags]: in as many processes as there are processors
  local name=$1 folder=$2 pattern=$3 began=$SECONDS broken
  shift 3
  mkdir -p "$out/$name"
  if ! go test "${race[@]}" "$@" -c -o "$out/$name.test" "$folder"; then result 1 "$name (build)"; return; fi
  (cd "$folder" && "$out/$name.test" -test.list "$pattern") | grep '^Test' > "$out/$name.names"
  echo "CHECK $name: $(wc -l < "$out/$name.names") tests, built in $((SECONDS - began)) s"
  shuf --random-source=<(yes) "$out/$name.names" | split -l 20 - "$out/$name/batch."
  (cd "$folder" && find "$out/$name" -name 'batch.*' | sort | xargs -P "$(nproc)" -I{} bash -c 'batch "$1" "$2" 1' _ "$out/$name.test" {})
  cat "$out/$name"/batch.*.log > "$out/$name.log"
  grep -oE '^--- (PASS|FAIL|SKIP): [A-Za-z0-9_]+' "$out/$name.log" | sort -u > "$out/$name.results"
  cut -d' ' -f3 "$out/$name.results" | sort -u | comm -13 - <(sort -u "$out/$name.names") > "$out/$name.unfinished"
  { grep '^--- FAIL' "$out/$name.results" | cut -d' ' -f3; cat "$out/$name.unfinished"; } | sort -u > "$out/$name.broken"
  echo "CHECK $name: $(grep -c PASS "$out/$name.results") passed, $(grep -c FAIL "$out/$name.results") failed, $(grep -c SKIP "$out/$name.results") skipped, $(wc -l < "$out/$name.unfinished") without a result, $(grep -c 'WARNING: DATA RACE' "$out/$name.log") data races, $((SECONDS - began)) s"
  if [ ! -s "$out/$name.broken" ] && ! grep -qv '^0$' "$out/$name"/batch.*.code; then result 0 "$name"; return; fi
  result 1 "$name"
  grep -E '^ +[a-z0-9_]+_test.go:[0-9]+:|^ *--- FAIL|^(panic:|fatal error:)' "$out/$name.log" | head -120 | cut -c1-600 | sed 's/^/CHECK   /'
  [ -s "$out/$name.broken" ] || return
  broken=$out/$name.broken
  cp "$broken" "$out/$name.again" && (cd "$folder" && batch "$out/$name.test" "$out/$name.again" 5)
  grep -oE '^--- (PASS|FAIL): [A-Za-z0-9_]+' "$out/$name.again.log" | sort | uniq -c | sed 's/^/CHECK   again, this branch: /'
  [ -d "$out/main" ] || git worktree add -q --detach "$out/main" $main_commit
  (cd "$out/main" && go test "${race[@]}" "$@" -c -o "$out/$name.main.test" "$folder") || return
  cp "$broken" "$out/$name.main" && (cd "$out/main/$folder" && batch "$out/$name.main.test" "$out/$name.main" 5)
  grep -oE '^--- (PASS|FAIL): [A-Za-z0-9_]+' "$out/$name.main.log" | sort | uniq -c | sed 's/^/CHECK   again, main: /'
}

case $part in
1)
  go list -test ./... > "$out/list.log" 2>&1
  result $? "go list -test ./... ($(grep -c '' "$out/list.log") lines)"
  grep -iE 'cycle|error' "$out/list.log" | head -20
  changed=$(git diff --name-only --diff-filter=d $main_commit HEAD~1 -- '*.go')
  # shellcheck disable=SC2086 # one argument per file
  unformatted=$(gofmt -l $changed)
  [ -z "$unformatted" ]
  result $? "format of $(echo "$changed" | wc -w) changed files $unformatted"
  go vet ./internal/resolver/... ./internal/indexer/... ./internal/parser/... ./internal/graph/... ./internal/mcp/... ./cmd/gortex/...
  result $? vet
  for half in 1 2; do
    go vet -tags="gortex_indexer_sharded,gortex_indexer_shard$half" ./internal/indexer
    result $? "vet, indexer half $half"
  done
  lint=golangci-lint-2.14.0-linux-amd64
  curl -sSfL "https://github.com/golangci/golangci-lint/releases/download/v2.14.0/$lint.tar.gz" | tar -xz -C "$out"
  "$out/$lint/golangci-lint" run --timeout=20m ./internal/resolver/... ./internal/indexer/... ./internal/parser/... ./internal/graph/... > "$out/lint.log" 2>&1
  result $? lint
  tail -30 "$out/lint.log" | cut -c1-400
  packages resolver ./internal/resolver/...
  packages parser ./internal/parser/...
  packages graph ./internal/graph/...
  ;;
2)
  for half in 1 2; do
    suite "indexer-half-$half" ./internal/indexer \
      'Go[A-Z]|Method|Caller|Call|Resol|Rebind|Incremental|Batch|Sav|Edit|Reindex|Restub|Dataflow|Flow|Parity|Extractor|Resta|Version|Whole|Scope|Detached|Overload|Receiver|Interface|Embed|Moved|Argument|Import|CrossRepo' \
      -tags="gortex_indexer_sharded,gortex_indexer_shard$half"
  done
  ;;
3)
  # shellcheck disable=SC2046 # one argument per file
  names=$(grep -hoE '^func Test[A-Za-z0-9_]+\(' $(grep -lE 'get_callers|find_usages|call_chain|get_dependen|find_implementations|dead_code|get_test_targets|"dispatch"|get_symbol_usages|relations' internal/mcp/*_test.go) | sed -E 's/^func (Test[A-Za-z0-9_]+)\(/\1/' | sort -u)
  suite tools ./internal/mcp "^($(echo "$names" | paste -sd'|' -))\$"
  ;;
esac
echo "CHECK part $part finished after $SECONDS s"
exit $failed
