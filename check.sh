#!/bin/bash
# A file that changes while it is parsed is applied from a second read. The next
# body of the file can join its pending relations. These tests check that the
# relations then cover both bodies.
#   part 1: the new tests with and without the change, many times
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
index 5c9fb8cd9..47972d320 100644
--- a/internal/indexer/watcher_catchup_carry_test.go
+++ b/internal/indexer/watcher_catchup_carry_test.go
@@ -12,6 +12,8 @@ import (
 	"math/rand"
 	"os"
 	"path/filepath"
+	"regexp"
+	"slices"
 	"sort"
 	"strings"
 	"testing"
@@ -203,6 +205,17 @@ func catchupEdges(store *store_sqlite.Store) []string {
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
@@ -215,7 +228,9 @@ func awaitCarriedTicket(t *testing.T, ticket *MutationTicket) MutationResult {
 }
 
 // Random overlapping edits, with the lane given up at every stage boundary,
-// must leave the relations a whole index of the final files has.
+// must leave the relations a whole index of the final files has. The files pass
+// each other's fields to each other's functions, so many links touch no node of
+// the file that records them.
 func TestParkedCatchupsMatchWholeIndex(t *testing.T) {
 	content := func(rng *rand.Rand, file int) string {
 		var b strings.Builder
@@ -223,19 +238,26 @@ func TestParkedCatchupsMatchWholeIndex(t *testing.T) {
 		for i := range rng.Intn(3) {
 			fmt.Fprintf(&b, "// shift %d\n", i)
 		}
+		fmt.Fprintf(&b, "type T%d struct{ A, B int }\n", file)
 		for fn := range 4 {
-			if rng.Intn(4) == 0 {
+			if fn > 1 && rng.Intn(4) == 0 {
 				continue // the declaration vanishes, or comes back
 			}
-			args := []string{"", "n int"}[rng.Intn(2)]
-			fmt.Fprintf(&b, "func F%d_%d(%s) {\n", file, fn, args)
+			param, owner := []string{"v", "n"}[rng.Intn(2)], rng.Intn(3)
+			if fn < 2 {
+				param, owner = "v", (file+fn+1)%3 // the signature stays, with a type of another file
+			}
+			fmt.Fprintf(&b, "func F%d_%d(%s int, t *T%d) {\n", file, fn, param, owner)
 			for range rng.Intn(3) {
-				fmt.Fprintf(&b, "\tF%d_%d()\n", rng.Intn(3), rng.Intn(4))
+				fmt.Fprintf(&b, "\tF%d_%d(t.%s, nil)\n", rng.Intn(3), rng.Intn(4), []string{"A", "B"}[rng.Intn(2)])
 			}
 			b.WriteString("}\n")
 		}
 		return b.String()
 	}
+	// A caller can lose its argument links into a function that vanishes or
+	// changes its signature until it is saved again (#2776).
+	changing := regexp.MustCompile(` -arg_of-> repo/f\d\.go::F\d_[23]\b`)
 	for seed := range int64(4) {
 		t.Run(fmt.Sprint(seed), func(t *testing.T) {
 			rng := rand.New(rand.NewSource(seed))
@@ -279,7 +301,17 @@ func TestParkedCatchupsMatchWholeIndex(t *testing.T) {
 			for _, e := range edits {
 				files[e.name] = e.content
 			}
-			require.Equal(t, catchupEdges(newCatchupCarryFixture(t, files).store), catchupEdges(parked.store))
+			whole := newCatchupCarryFixture(t, files).store
+			require.Equal(t, catchupEdges(whole), catchupEdges(parked.store))
+			unchanged := func(store *store_sqlite.Store) []string {
+				return slices.DeleteFunc(accessAndFlowEdges(store), changing.MatchString)
+			}
+			require.Equal(t, unchanged(whole), unchanged(parked.store))
+			for edge := range parked.store.EdgesByKinds([]graph.EdgeKind{graph.EdgeArgOf}) {
+				if !graph.IsUnresolvedTarget(edge.To) {
+					require.NotNil(t, parked.store.GetNode(edge.To), "an argument link ends at no node: %s", edge.To)
+				}
+			}
 			require.Empty(t, parked.store.RepoWork("repo"), "the owed-resolve record outlived the catch-up")
 			require.Empty(t, parked.watcher.TierPaths())
 			require.NotZero(t, parked.logs.FilterMessage("indexer: relation catch-up parked").Len(), "no hold gave the lane up")
@@ -325,6 +357,34 @@ func TestSaveWithPassedResultsGivesTheLaneBack(t *testing.T) {
 	require.Equal(t, false, parked[0].ContextMap()["started"], "the hold ran the resolver after the body")
 }
 
+// A body whose file changed while it was parsed is applied from a second read.
+// The next body of the file can join its pending relations, which must then
+// cover what the first body refers to.
+func TestBodyAfterASecondReadKeepsItsRelations(t *testing.T) {
+	const body = "func Run(t *T) {\n\tt.Do()\n\tUse(t.A)\n}\n"
+	files := map[string]string{
+		"callee.go": "package sample\ntype T struct{ A int }\nfunc (t *T) Do() {}\nfunc Use(v int) {}\n",
+		"caller.go": "package sample\n",
+	}
+	f := newCatchupCarryFixture(t, files)
+	extractor, ok := f.idx.registry.GetByLanguage("go")
+	require.True(t, ok)
+	saver := &savingExtractor{Extractor: extractor, trigger: "caller.go", path: filepath.Join(f.root, "caller.go")}
+	saver.armed.Store(true)
+	f.idx.registry.Register(saver)
+	f.logs.TakeAll()
+	f.park(t, "caller.go", files["caller.go"]+body)
+	f.idx.registry.Register(extractor)
+	require.NotZero(t, f.logs.FilterField(zap.String("phase", "chunk_fallback_parse_apply")).Len(), "the first body was applied from its parse")
+
+	files["caller.go"] += "// shift\n" + body
+	f.park(t, "caller.go", files["caller.go"])
+	require.True(t, f.idx.finishParkedCatchup())
+	whole := newCatchupCarryFixture(t, files).store
+	require.Equal(t, catchupEdges(whole), catchupEdges(f.store))
+	require.Equal(t, accessAndFlowEdges(whole), accessAndFlowEdges(f.store))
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
  local new='^TestBodyAfterASecondReadKeepsItsRelations$' random='^TestParkedCatchupsMatchWholeIndex$'
  files=$(git diff --name-only -- '*.go')
  # shellcheck disable=SC2086 # one argument per file
  echo "CHECK not formatted: $(gofmt -l $files | tr '\n' ' ')"
  go test -c -o "$out/with.test" "${flags[@]}" ./internal/indexer || return 3
  git checkout -q HEAD -- internal/indexer/indexer.go
  go test -c -o "$out/without.test" "${flags[@]}" ./internal/indexer || return 3
  git apply --include=internal/indexer/indexer.go "$out/change.patch" || return 2
  run() { # <with|without> <times> <tests>
    local code=0
    (cd internal/indexer && "$out/$1.test" -test.run "$3" -test.count "$2" -test.v -test.timeout 40m) > "$out/$1.log" 2>&1 || code=$?
    echo "CHECK $1 the change, $3, $2 times: exit $code, $(grep -cE '^ *--- PASS' "$out/$1.log") passed, $(grep -cE '^ *--- FAIL' "$out/$1.log") failed"
    grep -vE 'store_sqlite: |^\{|^ *--- PASS|^=== ' "$out/$1.log" | sed -E 's/ \([0-9.]+s\)//' | grep -E '^ *--- FAIL|^panic|DATA RACE' | sort | uniq -c
    grep -vE 'store_sqlite: |^\{' "$out/$1.log" | grep -E '^[[:space:]]+[-+] ' | sort | uniq -c | sort -rn | cut -c1-240 | sed -n 1,60p
    return $code
  }
  run without 3 "$new"
  run without 25 "$random"
  run with 50 "$new" || failed=1
  run with 50 "$random" || failed=1
  return $failed
}
main
exit $?
