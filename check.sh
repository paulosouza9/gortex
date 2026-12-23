#!/bin/bash
# A file that changes while it is parsed is applied from a second read. The next
# body of the file can join its pending relations. These tests check that the
# relations then cover both bodies.
#   part 1: the new tests with and without the change, vet and lint
#   parts 2 and 3: all tests of the indexer package with the change
set -uo pipefail
main() {
  local part=${PART:-1} out=${RUNNER_TEMP:-/tmp}/second-read failed=0
  mkdir -p "$out"
  cat > "$out/change.patch" <<'EOF_PATCH'
diff --git a/internal/indexer/indexer.go b/internal/indexer/indexer.go
index 419f40685..6f214c3bf 100644
--- a/internal/indexer/indexer.go
+++ b/internal/indexer/indexer.go
@@ -6481,6 +6481,9 @@ func (idx *Indexer) indexFile(
 			result:    result,
 			abSnap:    abSnap,
 		}}))
+		// Nothing has tried the references of this body yet. A body that joins
+		// this catch-up must not take them for ones that had stayed unresolved.
+		markerBatch.recordDeferredResolverEvidence(idx.resolver.EvidenceScoping(), []string{graphPath}, nil, nil)
 		// Stamped in the fact write above when the file has a type tier.
 		if !ledgerStamped && markerBatch.add(graphPath, false) {
 			idx.flushReparsePendingEnrichment(markerBatch)
diff --git a/internal/indexer/watcher_catchup_carry_test.go b/internal/indexer/watcher_catchup_carry_test.go
index 5c9fb8cd9..f7db00fa4 100644
--- a/internal/indexer/watcher_catchup_carry_test.go
+++ b/internal/indexer/watcher_catchup_carry_test.go
@@ -203,6 +203,17 @@ func catchupEdges(store *store_sqlite.Store) []string {
 	return out
 }
 
+// accessAndFlowEdges lists what catchupEdges leaves out: the fields a file reads
+// and writes, and the values it passes between other files.
+func accessAndFlowEdges(store *store_sqlite.Store) []string {
+	var out []string
+	for edge := range store.EdgesByKinds([]graph.EdgeKind{graph.EdgeReads, graph.EdgeWrites, graph.EdgeArgOf, graph.EdgeValueFlow, graph.EdgeReturnsTo}) {
+		out = append(out, fmt.Sprintf("%s -%s-> %s @%d", edge.From, edge.Kind, edge.To, edge.Line))
+	}
+	sort.Strings(out)
+	return out
+}
+
 func awaitCarriedTicket(t *testing.T, ticket *MutationTicket) MutationResult {
 	t.Helper()
 	select {
@@ -325,6 +336,40 @@ func TestSaveWithPassedResultsGivesTheLaneBack(t *testing.T) {
 	require.Equal(t, false, parked[0].ContextMap()["started"], "the hold ran the resolver after the body")
 }
 
+// A body whose file changed while it was parsed is applied from a second read.
+// When the next body of the file joins its pending relations, they must cover
+// both: what the first body refers to, and what waited for its declarations.
+func TestBodyAfterASecondReadJoinsAllItsRelations(t *testing.T) {
+	const (
+		header = "package sample\n"
+		callee = "type T struct{ A int }\nfunc (t *T) Do() {}\nfunc Use(v int) {}\n"
+	)
+	for _, test := range []struct{ name, saved, body, other, content string }{
+		{"references", "caller.go", "func Run(t *T) {\n\tt.Do()\n\tUse(t.A)\n}\n", "callee.go", callee},
+		{"declarations", "callee.go", callee, "caller.go", "func Run(t *T) {\n\tt.Do()\n\t_ = t.A\n}\n"},
+	} {
+		t.Run(test.name, func(t *testing.T) {
+			files := map[string]string{test.saved: header, test.other: header + test.content}
+			f := newCatchupCarryFixture(t, files)
+			extractor, ok := f.idx.registry.GetByLanguage("go")
+			require.True(t, ok)
+			saver := &savingExtractor{Extractor: extractor, trigger: test.saved, path: filepath.Join(f.root, test.saved)}
+			saver.armed.Store(true)
+			f.idx.registry.Register(saver)
+			f.logs.TakeAll()
+			f.park(t, test.saved, header+test.body)
+			f.idx.registry.Register(extractor)
+			require.NotZero(t, f.logs.FilterField(zap.String("phase", "chunk_fallback_parse_apply")).Len(), "the first body was applied from its parse")
+
+			files[test.saved] = header + "// shift\n" + test.body
+			f.park(t, test.saved, files[test.saved])
+			require.True(t, f.idx.finishParkedCatchup())
+			whole := newCatchupCarryFixture(t, files).store
+			require.Equal(t, append(catchupEdges(whole), accessAndFlowEdges(whole)...), append(catchupEdges(f.store), accessAndFlowEdges(f.store)...))
+		})
+	}
+}
+
 // An edit's ticket names the file it was issued for, also once a newer save
 // renamed another file into place. Otherwise the body of an edit that a newer
 // one overtook never completes its ticket.
EOF_PATCH
  git apply "$out/change.patch" || return 2
  git diff --stat
  if [ "$part" -gt 1 ]; then
    TEST_RACE=true go run ./scripts/ci-test --partition "indexer:$((part - 1))/2"
    return $?
  fi
  local files flags=(-tags=gortex_indexer_sharded,gortex_indexer_shard2 -race
    -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
  local new='^TestBodyAfterASecondReadJoinsAllItsRelations$'
  files=$(git diff --name-only -- '*.go')
  # shellcheck disable=SC2086 # one argument per file
  echo "CHECK not formatted: $(gofmt -l $files | tr '\n' ' ')"
  go test -c -o "$out/with.test" "${flags[@]}" ./internal/indexer || return 3
  git checkout -q HEAD -- internal/indexer/indexer.go
  go test -c -o "$out/without.test" "${flags[@]}" ./internal/indexer || return 3
  git apply --include=internal/indexer/indexer.go "$out/change.patch" || return 2
  run() { # <with|without> <times> <tests>
    (cd internal/indexer && "$out/$1.test" -test.run "$3" -test.count "$2" -test.v -test.timeout 40m) > "$out/$1.log" 2>&1
    echo "CHECK $1 the change, $2 times: exit $?, $(grep -cE '^ *--- PASS' "$out/$1.log") passed, $(grep -cE '^ *--- FAIL' "$out/$1.log") failed"
    grep -E '^ *--- FAIL|^panic|DATA RACE' "$out/$1.log" | sed -E 's/ \([0-9.]+s\)//' | sort | uniq -c
  }
  run without 5 "$new"
  grep -vE 'store_sqlite: |^\{' "$out/without.log" | grep -E 'Error|_test.go|^ *[+-]' | cut -c1-300 | head -60
  run with 50 "$new" || failed=1
  grep -vE 'store_sqlite: |^\{' "$out/with.log" | grep -E 'Error|_test.go|^ *[+-]' | cut -c1-300 | head -60
  run with 3 'Catchup|SecondRead|VersionRetry|DeferredResolver|MovedRefresh|TicketAfterReplace' || failed=1
  grep -vE 'store_sqlite: |^\{' "$out/with.log" | grep -E 'Error|_test.go|^ *[+-]' | cut -c1-300 | head -60
  go vet ./internal/indexer && echo "CHECK vet passed" || { echo "CHECK vet failed"; failed=1; }
  local lint=golangci-lint-2.14.0-linux-amd64
  curl -sSfL "https://github.com/golangci/golangci-lint/releases/download/v2.14.0/$lint.tar.gz" | tar -xz -C "$out"
  "$out/$lint/golangci-lint" run --timeout=20m ./internal/indexer 2>&1 | tail -30 | sed 's/^/CHECK lint: /'
  return $failed
}
main
exit $?
