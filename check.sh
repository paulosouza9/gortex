#!/bin/bash
# Applies random edits to three small files, first in a fixed order and then as
# overlapping saves, and compares the stored links with a whole index of the
# final files.
#   parts 1 and 2: this branch
#   parts 3 and 4: the main branch before and after its last batch
#   part 5: this branch, where a body applied from a second read counts as seen
set -uo pipefail
main() {
  local part=${PART:-1} out=${RUNNER_TEMP:-/tmp}/links
  mkdir -p "$out"
  if [ "$part" = 3 ]; then git checkout -q --detach 675cab3b61f740716e7cb336709750b981d672b4 || return 2; fi
  if [ "$part" = 4 ]; then git checkout -q --detach 70952d197de9b360e3946ccf6b5af5145d2918a1 || return 2; fi
  if [ "$part" = 5 ]; then
    python3 - <<'EOF_CHANGE' || return 2
path = "internal/indexer/indexer.go"
text = open(path).read()
anchor = "\t\t// Stamped in the fact write above when the file has a type tier.\n\t\tif !ledgerStamped && markerBatch.add(graphPath, false) {\n"
assert text.count(anchor) == 1
change = "\t\tmarkerBatch.recordDeferredResolverEvidence(idx.resolver.EvidenceScoping(), []string{graphPath}, nil, nil)\n"
open(path, "w").write(text.replace(anchor, change + anchor))
EOF_CHANGE
    git diff --stat
  fi
  echo "LINKSUM part $part runs:"
  git log -2 --format='LINKSUM   %h %s'
  cat > internal/indexer/link_check_test.go <<'EOF_GO_TEST'
//go:build !gortex_indexer_sharded || gortex_indexer_shard2

package indexer

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"maps"
	"math/rand"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/graph/store_sqlite"
)

// linkCheckContent is one random version of a file. The functions pass fields of
// the three files' types to each other. Functions 0 and 1 keep their signature;
// the others change it, vanish and come back.
func linkCheckContent(rng *rand.Rand, file int) string {
	var b strings.Builder
	b.WriteString("package sample\n")
	for i := range rng.Intn(3) {
		fmt.Fprintf(&b, "// shift %d\n", i)
	}
	fmt.Fprintf(&b, "type T%d struct{ A, B int }\n", file)
	for fn := range 4 {
		if fn > 1 && rng.Intn(4) == 0 {
			continue
		}
		param, owner := []string{"v", "n"}[rng.Intn(2)], rng.Intn(3)
		if fn < 2 {
			param, owner = "v", (file+fn+1)%3
		}
		fmt.Fprintf(&b, "func F%d_%d(%s int, t *T%d) {\n", file, fn, param, owner)
		for range rng.Intn(3) {
			fmt.Fprintf(&b, "\tF%d_%d(t.%s, nil)\n", rng.Intn(3), rng.Intn(4), []string{"A", "B"}[rng.Intn(2)])
		}
		b.WriteString("}\n")
	}
	return b.String()
}

type linkCheckEdit struct {
	name, content string
	pause         time.Duration
}

func linkCheckSeries(seed int64) (start map[string]string, edits []linkCheckEdit, final map[string]string) {
	rng := rand.New(rand.NewSource(seed))
	start = map[string]string{}
	for i := range 3 {
		start[fmt.Sprintf("f%d.go", i)] = linkCheckContent(rng, i)
	}
	final = maps.Clone(start)
	for range 30 {
		i := rng.Intn(3)
		next := linkCheckEdit{fmt.Sprintf("f%d.go", i), linkCheckContent(rng, i), time.Duration(rng.Intn(12)) * time.Millisecond}
		edits = append(edits, next)
		final[next.name] = next.content
		if rng.Intn(3) == 0 {
			edits = append(edits, next) // a second notification of the same bytes
		}
	}
	return start, edits, final
}

type linkCheckRow struct {
	kind, file, from, to string
	line                 int
}

func (r linkCheckRow) String() string {
	return strings.ReplaceAll(fmt.Sprintf("%s -%s-> %s @%s:%d", r.from, r.kind, r.to, r.file, r.line), "repo/", "")
}

// linkCheckRows reads every stored link with its origin. What the function Extra
// adds is left out: it only makes one more save of a file.
func linkCheckRows(store *store_sqlite.Store) map[linkCheckRow]string {
	rows := map[linkCheckRow]string{}
	for _, edge := range store.AllEdges() {
		if strings.Contains(edge.From, "::Extra") || strings.Contains(edge.To, "::Extra") {
			continue
		}
		rows[linkCheckRow{string(edge.Kind), edge.FilePath, edge.From, edge.To, edge.Line}] = edge.Origin
	}
	return rows
}

type linkCheckDiff struct {
	Class string `json:"class"`
	Row   string `json:"row"`
	file  string
}

var linkCheckChanging = regexp.MustCompile(`F\d_[23]\b`)

var linkCheckFamilies = map[string]string{
	"arg_of": "flow", "value_flow": "flow", "returns_to": "flow",
	"calls": "call", "references": "call", "typed_as": "call", "instantiates": "call", "implements": "call",
	"reads": "field", "writes": "field", "accesses_field": "field",
}

func linkCheckUnresolved(id string) bool { return strings.Contains(id, "unresolved::") }

// linkCheckSamePlace reports two links for the same place in the source.
func linkCheckSamePlace(a, b linkCheckRow) bool {
	if a.kind != b.kind || a.file != b.file || a.line != b.line {
		return false
	}
	if linkCheckFamilies[a.kind] == "flow" {
		left, _, _ := strings.Cut(a.to, "#")
		right, _, _ := strings.Cut(b.to, "#")
		return left == right
	}
	return a.from == b.from
}

// linkCheckCompare lists the links that got has and the whole index has not
// (+), and those it misses (-), each with what is wrong about it.
func linkCheckCompare(want, got map[linkCheckRow]string, exists func(id string) bool) []linkCheckDiff {
	var out []linkCheckDiff
	add := func(class, sign string, row linkCheckRow) {
		switch linkCheckFamilies[row.kind] {
		case "flow", "call":
			if linkCheckChanging.MatchString(row.to) {
				class += "/changing"
			} else {
				class += "/fixed"
			}
		}
		out = append(out, linkCheckDiff{class, sign + " " + row.String(), strings.TrimPrefix(row.file, "repo/")})
	}
	for row := range got {
		if _, ok := want[row]; ok {
			continue
		}
		var twin linkCheckRow
		found := false
		for candidate := range want {
			if linkCheckSamePlace(candidate, row) {
				twin, found = candidate, true
				break
			}
		}
		family := linkCheckFamilies[row.kind]
		switch {
		case family == "flow" && linkCheckUnresolved(row.from) && found && !linkCheckUnresolved(twin.from):
			add("flow_start_unresolved", "+", row)
		case family == "flow" && linkCheckUnresolved(row.from):
			add("flow_leftover_unresolved_start", "+", row)
		case family == "flow" && linkCheckUnresolved(row.to):
			add("flow_end_unresolved", "+", row)
		case family == "flow" && !exists(row.to):
			add("flow_target_gone", "+", row)
		case family == "flow" && found && twin.from == row.from:
			add("flow_stops_at_function", "+", row)
		case family == "flow":
			add("flow_leftover", "+", row)
		case family != "" && linkCheckUnresolved(row.to) && found && !linkCheckUnresolved(twin.to):
			add(family+"_unresolved", "+", row)
		case family != "":
			add(family+"_other", "+", row)
		default:
			add("other_"+row.kind, "+", row)
		}
	}
	for row := range want {
		if _, ok := got[row]; ok {
			continue
		}
		replaced := false
		for candidate := range got {
			if _, known := want[candidate]; !known && linkCheckSamePlace(candidate, row) {
				replaced = true
				break
			}
		}
		family := linkCheckFamilies[row.kind]
		switch {
		case family != "" && replaced:
			add(family+"_expected", "-", row)
		case family != "":
			add(family+"_lost", "-", row)
		default:
			add("other_"+row.kind, "-", row)
		}
	}
	slices.SortFunc(out, func(a, b linkCheckDiff) int { return strings.Compare(a.Class+a.Row, b.Class+b.Row) })
	return out
}

type linkCheckEvent struct {
	at   time.Time
	text string
}

// linkCheckEvents is what the indexer did, in order.
type linkCheckEvents struct {
	mu   sync.Mutex
	list []linkCheckEvent
}

func (e *linkCheckEvents) add(text string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.list = append(e.list, linkCheckEvent{time.Now(), text})
}

func (e *linkCheckEvents) all() []linkCheckEvent {
	e.mu.Lock()
	defer e.mu.Unlock()
	return slices.Clone(e.list)
}

func (e *linkCheckEvents) watch(t *testing.T, f *catchupCarryFixture) {
	names := func(paths []string) string { return strings.ReplaceAll(strings.Join(paths, ","), "repo/", "") }
	t.Cleanup(SetStructuralReplaceHookForTest(func(writer string, paths []string) { e.add(writer + " " + names(paths)) }))
	f.idx.incrementalCatchupHook = func(kind string, files []string) { e.add(kind + " " + names(files)) }
}

// chains lists per file how its bodies were applied, one group for each resolver
// pass: P from the parse prepared for the edit, R from a second read, after the
// file had changed while it was parsed.
func (e *linkCheckEvents) chains() map[string]string {
	open, done := map[string]string{}, map[string][]string{}
	for _, event := range e.all() {
		writer, files, _ := strings.Cut(event.text, " ")
		switch writer {
		case "indexFile":
			open[files] += "R"
		case "structuralBatchAdded":
			for _, file := range strings.Split(files, ",") {
				open[file] += "P"
			}
		case "resolverCatchup":
			for file, chain := range open {
				done[file] = append(done[file], chain)
			}
			clear(open)
		}
	}
	out := map[string]string{}
	for file, chains := range done {
		out[file] = strings.Join(chains, ",")
	}
	for file, chain := range open {
		out[file] += "," + chain + "?"
	}
	return out
}

// linkCheckJournal lets the database record every write of an argument link and
// of a field reference.
func linkCheckJournal(t *testing.T, path string) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", path+"?_pragma=busy_timeout(5000)")
	require.NoError(t, err)
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { _ = db.Close() })
	for _, statement := range []string{
		`CREATE TABLE link_check_journal (seq INTEGER PRIMARY KEY, at TEXT, op TEXT, kind TEXT, file TEXT, line INTEGER,
			old_from TEXT NOT NULL DEFAULT '', old_to TEXT NOT NULL DEFAULT '', new_from TEXT NOT NULL DEFAULT '', new_to TEXT NOT NULL DEFAULT '')`,
		`CREATE TRIGGER link_check_added AFTER INSERT ON edges WHEN NEW.kind IN ('arg_of','reads') BEGIN
			INSERT INTO link_check_journal(at,op,kind,file,line,new_from,new_to)
			VALUES (strftime('%H:%M:%f','now'),'add',NEW.kind,NEW.file_path,NEW.line,NEW.from_id,NEW.to_id); END`,
		`CREATE TRIGGER link_check_removed AFTER DELETE ON edges WHEN OLD.kind IN ('arg_of','reads') BEGIN
			INSERT INTO link_check_journal(at,op,kind,file,line,old_from,old_to)
			VALUES (strftime('%H:%M:%f','now'),'remove',OLD.kind,OLD.file_path,OLD.line,OLD.from_id,OLD.to_id); END`,
		`CREATE TRIGGER link_check_changed AFTER UPDATE ON edges WHEN NEW.kind IN ('arg_of','reads') BEGIN
			INSERT INTO link_check_journal(at,op,kind,file,line,old_from,old_to,new_from,new_to)
			VALUES (strftime('%H:%M:%f','now'),'change',NEW.kind,NEW.file_path,NEW.line,OLD.from_id,OLD.to_id,NEW.from_id,NEW.to_id); END`,
	} {
		_, err := db.Exec(statement)
		require.NoError(t, err)
	}
	return db
}

// linkCheckTimeline is the journal of one file with the indexer's steps between
// its rows, from the file's second last body on.
func linkCheckTimeline(events []linkCheckEvent, db *sql.DB, file string) []string {
	const clock = "15:04:05.000"
	type entry struct{ at, text string }
	var entries []entry
	from, bodies := "", 0
	for i := len(events) - 1; i >= 0 && bodies < 2; i-- {
		writer, files, _ := strings.Cut(events[i].text, " ")
		if (writer == "indexFile" || writer == "structuralBatch") && slices.Contains(strings.Split(files, ","), file) {
			bodies++
			from = events[i].at.UTC().Format(clock)
		}
	}
	for _, event := range events {
		if at := event.at.UTC().Format(clock); at >= from {
			entries = append(entries, entry{at, "== " + event.text})
		}
	}
	rows, err := db.Query(`SELECT at, op, kind, line, old_from, old_to, new_from, new_to FROM link_check_journal WHERE file = ? AND at >= ? ORDER BY seq`, "repo/"+file, from)
	if err != nil {
		return []string{err.Error()}
	}
	defer func() { _ = rows.Close() }()
	for rows.Next() {
		var at, op, kind, oldFrom, oldTo, newFrom, newTo string
		var line int
		if err := rows.Scan(&at, &op, &kind, &line, &oldFrom, &oldTo, &newFrom, &newTo); err != nil {
			return []string{err.Error()}
		}
		text := fmt.Sprintf("     %s %s @%d", op, kind, line)
		if oldFrom != "" {
			text += " [" + oldFrom + " -> " + oldTo + "]"
		}
		if newFrom != "" {
			text += " => [" + newFrom + " -> " + newTo + "]"
		}
		entries = append(entries, entry{at, strings.ReplaceAll(text, "repo/", "")})
	}
	slices.SortStableFunc(entries, func(a, b entry) int { return strings.Compare(a.at, b.at) })
	out := make([]string, 0, len(entries))
	for _, e := range entries {
		out = append(out, e.at+" "+e.text)
	}
	return out
}

type linkCheckRun struct {
	Process string            `json:"p"`
	Run     int               `json:"run"`
	Seed    int64             `json:"seed"`
	Journal bool              `json:"journal"`
	Chains  map[string]string `json:"chains"`
	Done    bool              `json:"done"`
	Rows    []linkCheckDiff   `json:"rows,omitempty"`
	Saved   bool              `json:"saved,omitempty"`
	After   []linkCheckDiff   `json:"after,omitempty"`
	Events  []string          `json:"events,omitempty"`
}

// linkCheckSettle waits until the tickets are done and nothing is parked.
func linkCheckSettle(t *testing.T, f *catchupCarryFixture, tickets ...*MutationTicket) {
	t.Helper()
	for _, ticket := range tickets {
		require.NoError(t, awaitCarriedTicket(t, ticket).Err)
	}
	require.Eventually(t, func() bool {
		_, _, _, carried := f.idx.carriedCatchup(f.watcher.newerGenerationQueued)
		return !carried
	}, 20*time.Second, 2*time.Millisecond)
}

// TestLinkCheckRandomSaves repeats random series of overlapping saves for a fixed
// time and prints every difference to a whole index of the final files.
func TestLinkCheckRandomSaves(t *testing.T) {
	minutes, err := strconv.ParseFloat(os.Getenv("LINK_CHECK_MINUTES"), 64)
	if err != nil {
		t.Skip("LINK_CHECK_MINUTES is not set")
	}
	deadline := time.Now().Add(time.Duration(minutes * float64(time.Minute)))
	type series struct {
		seed         int64
		start, final map[string]string
		edits        []linkCheckEdit
		want         map[linkCheckRow]string
	}
	var all []*series
	for _, text := range strings.Split(os.Getenv("LINK_CHECK_SEEDS"), ",") {
		seed, err := strconv.ParseInt(text, 10, 64)
		require.NoError(t, err)
		s := &series{seed: seed}
		s.start, s.edits, s.final = linkCheckSeries(seed)
		t.Run(fmt.Sprintf("whole_%d", seed), func(t *testing.T) {
			s.want = linkCheckRows(newCatchupCarryFixture(t, s.final).store)
		})
		require.NotEmpty(t, s.want)
		all = append(all, s)
	}
	detailed, described := 0, 0
	for run := 0; time.Now().Before(deadline); run++ {
		s, journal := all[run%len(all)], (run/len(all))%2 == 1
		t.Run(fmt.Sprintf("run_%d", run), func(t *testing.T) {
			record := linkCheckRun{Process: os.Getenv("LINK_CHECK_PROCESS"), Run: run, Seed: s.seed, Journal: journal}
			defer func() {
				data, err := json.Marshal(record)
				if err == nil {
					fmt.Printf("LINKCHECK %s\n", data)
				}
			}()
			f := newCatchupCarryFixture(t, s.start)
			var db *sql.DB
			if journal {
				db = linkCheckJournal(t, f.dbPath)
			}
			events := &linkCheckEvents{}
			events.watch(t, f)
			f.watcher.catchupBudget, f.watcher.catchupForce = time.Nanosecond, 40*time.Millisecond
			f.logs.TakeAll()
			var tickets []*MutationTicket
			for _, edit := range s.edits {
				tickets = append(tickets, f.save(t, edit.name, edit.content))
				time.Sleep(edit.pause)
			}
			linkCheckSettle(t, f, tickets...)
			exists := func(id string) bool { return f.store.GetNode(id) != nil }
			record.Rows = linkCheckCompare(s.want, linkCheckRows(f.store), exists)
			record.Chains, record.Done = events.chains(), true
			if len(record.Rows) == 0 {
				return
			}
			first := slices.IndexFunc(record.Rows, func(d linkCheckDiff) bool {
				return strings.HasPrefix(d.Class, "flow_start_unresolved") || d.Class == "field_unresolved"
			})
			if first >= 0 {
				steps := events.all()
				for _, entry := range f.logs.All() {
					fields := entry.ContextMap()
					switch entry.Message {
					case "indexer: relation catch-up parked", "indexer: relation catch-up started", "indexer: newer edit overtook a body", "incremental reindex: failed to index file":
						steps = append(steps, linkCheckEvent{entry.Time, fmt.Sprintf("log: %s started=%v bodies=%v overdue=%v covers=%v", entry.Message, fields["started"], fields["bodies"], fields["overdue"], fields["covers_ticket"])})
					case "resolver: incremental files phases":
						steps = append(steps, linkCheckEvent{entry.Time, fmt.Sprintf("log: resolved %v files, outgoing=%v incoming=%v carried=%v skipped=%v", fields["files"], fields["outgoing_pending"], fields["incoming_pending"], fields["carried_keys"], fields["carried_skipped"])})
					}
				}
				slices.SortStableFunc(steps, func(a, b linkCheckEvent) int { return a.at.Compare(b.at) })
				if described < 20 {
					described++
					for _, step := range steps[max(0, len(steps)-70):] {
						record.Events = append(record.Events, step.at.UTC().Format("05.000 ")+step.text)
					}
				}
				if journal && detailed < 5 {
					detailed++
					for _, line := range linkCheckTimeline(steps, db, record.Rows[first].file) {
						fmt.Printf("LINKTIME p%s run=%d seed=%d %s\n", record.Process, run, s.seed, line)
					}
				}
			}
			// Is it repaired when the files that record the links are saved once more?
			files := map[string]bool{}
			for _, row := range record.Rows {
				if _, saved := s.final[row.file]; saved {
					files[row.file] = true
				}
			}
			for i, name := range slices.Sorted(maps.Keys(files)) {
				linkCheckSettle(t, f, f.save(t, name, s.final[name]+fmt.Sprintf("func Extra%d() {}\n", i)))
			}
			record.After = linkCheckCompare(s.want, linkCheckRows(f.store), exists)
			record.Saved = true
		})
	}
}

// linkCheckApply applies one body and leaves its relations to a later hold, as a
// hold with a newer edit waiting does. With reread the file grows while it is
// parsed, so the body is applied from a second read.
func linkCheckApply(t *testing.T, f *catchupCarryFixture, name, content string, reread bool) {
	t.Helper()
	path := filepath.Join(f.root, name)
	if reread {
		extractor, ok := f.idx.registry.GetByLanguage("go")
		require.True(t, ok)
		cut := strings.LastIndex(content, "func ")
		saver := &savingExtractor{Extractor: extractor, trigger: name, path: path, line: content[cut:]}
		saver.armed.Store(true)
		f.idx.registry.Register(saver)
		defer f.idx.registry.Register(extractor)
		content = content[:cut]
	}
	require.NoError(t, os.WriteFile(path, []byte(content), 0600))
	hold := &catchupHold{began: time.Now(), budget: time.Nanosecond, forceAfter: time.Hour, newer: func(string, uint64) bool { return false },
		landing: &catchupLanding{watcher: f.watcher, path: path}}
	mode := f.watcher.pointRelationsMode(path, 0, nil)
	mode.hold = hold
	_, err := f.mi.incrementalReindexRepoRawMode("repo", []string{path}, mode)
	require.NoError(t, err)
}

// linkCheckReport prints and fails on every difference to a whole index.
func linkCheckReport(t *testing.T, f *catchupCarryFixture, when string, chains map[string]string, want map[linkCheckRow]string) {
	t.Helper()
	got := linkCheckRows(f.store)
	diffs := linkCheckCompare(want, got, func(id string) bool { return f.store.GetNode(id) != nil })
	fmt.Printf("LINKORDER %s %s applied=%v differences=%d\n", t.Name(), when, chains, len(diffs))
	for _, diff := range diffs {
		fmt.Printf("LINKORDER      %s: %s\n", diff.Class, diff.Row)
	}
	for row, origin := range want {
		if other, ok := got[row]; ok && other != origin && linkCheckFamilies[row.kind] != "" {
			fmt.Printf("LINKORDER      origin %q, whole index %q: %s\n", other, origin, row)
		}
	}
	if len(diffs) > 0 {
		t.Errorf("%s: %d differences to a whole index", when, len(diffs))
	}
}

// TestLinkCheckOrderTwoBodies applies two bodies of one file before the resolver
// has run, the first one from the prepared parse or from a second read.
func TestLinkCheckOrderTwoBodies(t *testing.T) {
	start := map[string]string{
		"f0.go": "package sample\ntype T0 struct{ A, B int }\nfunc F0_0(v int, t *T1) {\n}\nfunc F0_1(v int, t *T2) {\n}\n",
		"f1.go": "package sample\ntype T1 struct{ A, B int }\nfunc (t *T1) Do() {}\nfunc F1_0(v int, t *T2) {\n}\nfunc F1_1(v int, t *T0) {\n}\n",
		"f2.go": "package sample\ntype T2 struct{ A, B int }\nfunc (t *T2) Do() {}\nfunc F2_0(v int, t *T0) {\n}\n",
	}
	first := "package sample\ntype T0 struct{ A, B int }\nfunc F0_0(v int, t *T1) {\n\tF1_1(t.A, nil)\n\tt.Do()\n}\nfunc F0_1(v int, t *T2) {\n}\n"
	second := "package sample\n// shift\ntype T0 struct{ A, B int }\nfunc F0_0(v int, t *T1) {\n\tF1_1(t.A, nil)\n\tt.Do()\n\tF2_0(t.A, nil)\n}\nfunc F0_1(v int, t *T2) {\n}\n"
	for _, order := range []string{"prepared,prepared", "reread,prepared", "reread,reread", "prepared,reread", "reread,resolve,prepared"} {
		t.Run(order, func(t *testing.T) {
			f := newCatchupCarryFixture(t, start)
			events := &linkCheckEvents{}
			events.watch(t, f)
			bodies := []string{first, second}
			for _, step := range strings.Split(order, ",") {
				if step == "resolve" {
					f.idx.finishParkedCatchup()
					continue
				}
				linkCheckApply(t, f, "f0.go", bodies[0], step == "reread")
				bodies = bodies[1:]
			}
			f.idx.finishParkedCatchup()
			chains := events.chains()
			final := maps.Clone(start)
			final["f0.go"] = second
			want := linkCheckRows(newCatchupCarryFixture(t, final).store)
			linkCheckReport(t, f, "after both bodies", chains, want)
			linkCheckApply(t, f, "f0.go", second+"func Extra() {}\n", false)
			f.idx.finishParkedCatchup()
			linkCheckReport(t, f, "after one more save", nil, want)
		})
	}
}

// TestLinkCheckOrderOtherFile saves the file of the called function, or of the
// field passed to it, without changing a declaration.
func TestLinkCheckOrderOtherFile(t *testing.T) {
	start := map[string]string{
		"f0.go": "package sample\ntype T0 struct{ A, B int }\nfunc F0_0(v int, t *T2) {\n\tF1_1(t.A, nil)\n}\n",
		"f1.go": "package sample\ntype T1 struct{ A, B int }\nfunc F1_1(v int, t *T0) {\n}\n",
		"f2.go": "package sample\ntype T2 struct{ A, B int }\nfunc F2_0(v int, t *T0) {\n}\n",
	}
	for _, name := range []string{"f1.go", "f2.go"} {
		for _, reread := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/reread=%t", name, reread), func(t *testing.T) {
				f := newCatchupCarryFixture(t, start)
				events := &linkCheckEvents{}
				events.watch(t, f)
				final := maps.Clone(start)
				final[name] = strings.Replace(start[name], "package sample\n", "package sample\n// shift\n", 1)
				linkCheckApply(t, f, name, final[name], reread)
				f.idx.finishParkedCatchup()
				chains := events.chains()
				want := linkCheckRows(newCatchupCarryFixture(t, final).store)
				linkCheckReport(t, f, "after the save", chains, want)
				linkCheckApply(t, f, "f0.go", final["f0.go"]+"func Extra() {}\n", false)
				f.idx.finishParkedCatchup()
				linkCheckReport(t, f, "after one save of the caller", nil, want)
			})
		}
	}
}

// linkCheckStep applies one body from the parse prepared for it ("P") or from a
// second read ("R"), or lets the parked resolver pass run ("|").
type linkCheckStep struct{ op, name, content string }

func (s linkCheckStep) String() string { return s.op + strings.TrimSuffix(s.name, ".go") }

func linkCheckSteps(seed int64) (start map[string]string, steps []linkCheckStep) {
	rng := rand.New(rand.NewSource(seed))
	start = map[string]string{}
	for i := range 3 {
		start[fmt.Sprintf("f%d.go", i)] = linkCheckContent(rng, i)
	}
	for range 3 + rng.Intn(6) {
		if rng.Intn(4) == 0 {
			steps = append(steps, linkCheckStep{op: "|"})
			continue
		}
		i := rng.Intn(3)
		steps = append(steps, linkCheckStep{[]string{"P", "P", "R"}[rng.Intn(3)], fmt.Sprintf("f%d.go", i), linkCheckContent(rng, i)})
	}
	return start, steps
}

func linkCheckFinal(start map[string]string, steps []linkCheckStep) map[string]string {
	final := maps.Clone(start)
	for _, step := range steps {
		if step.op != "|" {
			final[step.name] = step.content
		}
	}
	return final
}

// linkCheckRunSteps returns the differences to a whole index after the steps, and
// the timeline of the named file if there is one.
func linkCheckRunSteps(t *testing.T, start map[string]string, steps []linkCheckStep, file string) (diffs []linkCheckDiff, timeline []string) {
	t.Helper()
	t.Run("steps", func(t *testing.T) {
		f := newCatchupCarryFixture(t, start)
		var db *sql.DB
		events := &linkCheckEvents{}
		if file != "" {
			db = linkCheckJournal(t, f.dbPath)
			events.watch(t, f)
		}
		for _, step := range steps {
			if step.op == "|" {
				f.idx.finishParkedCatchup()
				continue
			}
			linkCheckApply(t, f, step.name, step.content, step.op == "R")
		}
		f.idx.finishParkedCatchup()
		if file != "" {
			timeline = linkCheckTimeline(events.all(), db, file)
		}
		got := linkCheckRows(f.store)
		exists := func(id string) bool { return f.store.GetNode(id) != nil }
		diffs = linkCheckCompare(linkCheckRows(newCatchupCarryFixture(t, linkCheckFinal(start, steps)).store), got, exists)
	})
	return diffs, timeline
}

// TestLinkCheckRandomOrders runs random orders of bodies and resolver passes, one
// after the other, so that an order gives the same result again. It prints the
// differences to a whole index, then the shortest order for each kind of them.
func TestLinkCheckRandomOrders(t *testing.T) {
	minutes, err := strconv.ParseFloat(os.Getenv("LINK_CHECK_ORDER_MINUTES"), 64)
	if err != nil {
		t.Skip("LINK_CHECK_ORDER_MINUTES is not set")
	}
	first, err := strconv.ParseInt(os.Getenv("LINK_CHECK_FIRST"), 10, 64)
	require.NoError(t, err)
	limit := time.Duration(minutes * float64(time.Minute))
	deadline := time.Now().Add(limit)
	examples := map[string]int64{}
	seed := first
	for ; time.Now().Before(deadline); seed += 4 {
		start, steps := linkCheckSteps(seed)
		diffs, _ := linkCheckRunSteps(t, start, steps, "")
		counts := map[string]int{}
		for _, diff := range diffs {
			if !strings.Contains(diff.Class, "_expected") {
				counts[diff.Class]++
			}
		}
		if len(counts) == 0 {
			continue
		}
		var classes []string
		for _, class := range slices.Sorted(maps.Keys(counts)) {
			classes = append(classes, fmt.Sprintf("%s:%d", class, counts[class]))
			if _, known := examples[class]; !known {
				examples[class] = seed
			}
		}
		fmt.Printf("LINKSEED %d %s %v\n", seed, strings.Join(classes, ","), steps)
	}
	fmt.Printf("LINKSEEDS first=%d next=%d\n", first, seed)
	deadline = time.Now().Add(limit / 2)
	explained := map[string]bool{}
	for _, prefix := range []string{"flow_start", "field_", "flow_leftover", "flow_target", "flow_end", "flow_stops", "call_", "flow_"} {
		for _, class := range slices.Sorted(maps.Keys(examples)) {
			if strings.HasPrefix(class, prefix) && !explained[class] && time.Now().Before(deadline) {
				explained[class] = true
				linkCheckExplain(t, examples[class], class)
			}
		}
	}
}

// linkCheckExplain leaves out every step that a difference of this kind does not
// need, and prints what is left with what the store wrote.
func linkCheckExplain(t *testing.T, seed int64, class string) {
	t.Helper()
	start, steps := linkCheckSteps(seed)
	say := func(text string) { fmt.Printf("LINKCASE %d %s: %s\n", seed, class, text) }
	of := func(diffs []linkCheckDiff) (out []linkCheckDiff) {
		for _, diff := range diffs {
			if diff.Class == class {
				out = append(out, diff)
			}
		}
		return out
	}
	needed := func(steps []linkCheckStep) bool {
		diffs, _ := linkCheckRunSteps(t, start, steps, "")
		return len(of(diffs)) > 0
	}
	if !needed(steps) {
		say("does not happen again")
		return
	}
	for i := 0; i < len(steps); {
		if less := slices.Delete(slices.Clone(steps), i, i+1); needed(less) {
			steps = less
		} else {
			i++
		}
	}
	for i := range steps {
		if steps[i].op == "R" {
			plain := slices.Clone(steps)
			plain[i].op = "P"
			if needed(plain) {
				steps = plain
			}
		}
	}
	diffs, _ := linkCheckRunSteps(t, start, steps, "")
	rows := of(diffs)
	if len(rows) == 0 {
		say("does not happen every time")
		return
	}
	say(fmt.Sprintf("needs %v", steps))
	for _, name := range slices.Sorted(maps.Keys(start)) {
		say(fmt.Sprintf("start %s %q", name, start[name]))
	}
	for _, step := range steps {
		say(fmt.Sprintf("%v %q", step, step.content))
	}
	for _, diff := range diffs {
		say(diff.Class + ": " + diff.Row)
	}
	_, timeline := linkCheckRunSteps(t, start, steps, rows[0].file)
	for _, line := range timeline {
		say(line)
	}
	again := append(slices.Clone(steps), linkCheckStep{op: "|"})
	again = append(again, linkCheckStep{"P", rows[0].file, linkCheckFinal(start, steps)[rows[0].file] + "func Extra() {}\n"})
	diffs, _ = linkCheckRunSteps(t, start, again, "")
	say(fmt.Sprintf("after one more save of %s:", rows[0].file))
	for _, diff := range diffs {
		say("     " + diff.Class + ": " + diff.Row)
	}
}
EOF_GO_TEST
  cat > "$out/summary.py" <<'EOF_SUMMARY'
import collections, glob, json, re, sys

if sys.argv[2:] == ["orders"]:
    count, classes, both = 0, collections.Counter(), 0
    for path in sorted(glob.glob(sys.argv[1] + "/o?.log")):
        ended = False
        for line in open(path, errors="replace"):
            if line.startswith("LINKSEED "):
                found = [c.rsplit(":", 1)[0] for c in line.split(" ", 3)[2].split(",")]
                classes.update(found)
                both += any(not c.startswith("other_") for c in found)
            elif line.startswith("LINKSEEDS "):
                first, last = (int(x.split("=")[1]) for x in line.split()[1:3])
                count, ended = count + (last - first) // 4, True
        if not ended:
            print("LINKSUM", path.rsplit("/", 1)[1], "did not finish")
    print("LINKSUM random orders: %d, %d with a difference" % (count, both))
    for name, orders in classes.most_common():
        print("LINKSUM   %5d orders  %s" % (orders, name))
    sys.exit()

runs = []
for path in sorted(glob.glob(sys.argv[1] + "/p?.log")):
    for line in open(path, errors="replace"):
        if line.startswith("LINKCHECK "):
            try:
                runs.append(json.loads(line[10:]))
            except ValueError:
                print("unreadable line in", path)

def known(row):
    return not row["class"].startswith("other_")

def wrong_start(rows):
    return any(r["class"].startswith("flow_start_unresolved") or r["class"] == "field_unresolved" for r in rows)

def reread_then_prepared(run):
    return any(re.search("R+P", chain) for chain in (run.get("chains") or {}).values())

print("LINKSUM part total: %d runs" % len(runs))
for seed in sorted({r["seed"] for r in runs}):
    mine = [r for r in runs if r["seed"] == seed]
    done = [r for r in mine if r.get("done")]
    bad = [r for r in done if any(known(d) for d in r.get("rows", []))]
    print("LINKSUM series %d: %d runs finished, %d not, %d with a difference" % (seed, len(done), len(mine) - len(done), len(bad)))
    for journal in (False, True):
        group = [r for r in done if r["journal"] == journal]
        print("LINKSUM   journal=%s: %d runs, %d with a difference, %d with an unresolved start or field"
              % (journal, len(group), sum(1 for r in group if r in bad), sum(1 for r in group if wrong_start(r.get("rows", [])))))
    in_runs, links, after = collections.Counter(), collections.Counter(), collections.Counter()
    for r in done:
        in_runs.update({d["class"] for d in r.get("rows", [])})
        links.update(d["class"] for d in r.get("rows", []))
        after.update({d["class"] for d in r.get("after", [])})
    print("LINKSUM   runs  links  runs that still have it after one more save of the recording files")
    for name in sorted(set(in_runs) | set(after), key=lambda c: (-in_runs[c], c)):
        print("LINKSUM   %5d %6d  %5d  %s" % (in_runs[name], links[name], after[name], name))
    table = collections.Counter((reread_then_prepared(r), wrong_start(r.get("rows", []))) for r in done)
    print("LINKSUM   a second read joined by a prepared body: yes: %d runs, %d with an unresolved start or field; no: %d runs, %d"
          % (table[True, True] + table[True, False], table[True, True], table[False, True] + table[False, False], table[False, True]))

sets = collections.Counter()
for r in runs:
    rows = tuple("%s: %s" % (d["class"], d["row"]) for d in r.get("rows", []) if known(d))
    if rows:
        sets[r["seed"], rows] += 1
numbers = {}
print("LINKSUM the %d different sets of links, most frequent first" % len(sets))
for (seed, rows), count in sets.most_common():
    numbers[seed, rows] = len(numbers) + 1
    print("LINKSET %d: series %d, %d runs" % (len(numbers), seed, count))
    for row in rows:
        print("LINKSET      " + row)
print("LINKSUM every run with a difference: process/run, series, set, how each file's bodies were applied")
for r in runs:
    rows = tuple("%s: %s" % (d["class"], d["row"]) for d in r.get("rows", []) if known(d))
    if rows:
        print("LINKRUN p%s/%d series=%d set=%d %s" % (r["p"], r["run"], r["seed"], numbers[r["seed"], rows],
              " ".join("%s:%s" % item for item in sorted((r.get("chains") or {}).items()))))
print("LINKSUM steps of the first runs with an unresolved start or field")
for r in runs:
    if r.get("events"):
        print("LINKSTEP p%s/%d series=%d after one more save: %s" % (r["p"], r["run"], r["seed"], [d["row"] for d in r.get("after", []) if known(d)]))
        for event in r["events"]:
            print("LINKSTEP      " + event)
EOF_SUMMARY
  local flags=(-tags=gortex_indexer_sharded,gortex_indexer_shard2 -race
    -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
  gofmt -l internal/indexer/link_check_test.go
  local began=$SECONDS
  go test -c -o "$out/links.test" "${flags[@]}" ./internal/indexer || return 3
  echo "LINKSUM built in $((SECONDS - began)) s"
  cd internal/indexer || return 2
  local offset=0
  if [ "$part" = 2 ]; then offset=100000; fi # the others run the same orders
  run() { # <worker> <test>: one process with a home and a temp folder of its own
    local home=$out/w$1
    mkdir -p "$home/h" "$home/t"
    env HOME="$home/h" TMPDIR="$home/t" XDG_CONFIG_HOME="$home/h/.config" XDG_CACHE_HOME="$home/h/.cache" \
      XDG_DATA_HOME="$home/h/.local/share" XDG_STATE_HOME="$home/h/.local/state" \
      LINK_CHECK_PROCESS="$1" LINK_CHECK_FIRST="$((offset + $1))" \
      "$out/links.test" -test.run "$2" -test.v -test.timeout 150m
  }
  local worker problems='^--- |^panic|^fatal|DATA RACE|Error:|_test.go:[0-9]+: '
  run 0 '^TestLinkCheckOrder' > "$out/order.log" 2>&1
  echo "LINKSUM fixed orders: exit $?"
  grep -E "^LINKORDER|^ *--- |$problems" "$out/order.log" | grep -v 'store_sqlite: ' | cut -c1-400

  export LINK_CHECK_ORDER_MINUTES=${LINK_ORDER_MINUTES:-12}
  for worker in 1 2 3 4; do
    run $worker '^TestLinkCheckRandomOrders$' > "$out/o$worker.log" 2>&1 &
  done
  wait
  grep -hE "$problems" "$out"/o?.log | grep -v 'store_sqlite: ' | sort | uniq -c | sort -rn | head -20 | cut -c1-400
  python3 "$out/summary.py" "$out" orders
  grep -hE '^LINKCASE' "$out"/o?.log | cut -c1-900

  export LINK_CHECK_MINUTES=${LINK_MINUTES:-45} LINK_CHECK_SEEDS=2,3
  for worker in 1 2 3 4; do
    run $worker '^TestLinkCheckRandomSaves$' > "$out/p$worker.log" 2>&1 &
  done
  wait
  grep -hE "$problems" "$out"/p?.log | grep -v 'store_sqlite: ' | sort | uniq -c | sort -rn | head -40 | cut -c1-400
  python3 "$out/summary.py" "$out"
  grep -hE '^LINKTIME' "$out"/p?.log | cut -c1-300
  grep -hE '^LINKSEED' "$out"/o?.log | sort -k2,2n | cut -c1-400
  return 0
}
main
exit $?
