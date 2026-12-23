package indexer

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.uber.org/zap"
	"go.uber.org/zap/zaptest/observer"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/parser"
	"github.com/zzet/gortex/internal/parser/languages"
)

// Links to declarations that a save moves to another file follow them, also
// when an argument link recorded in a caller's file starts in the saved file
// and that caller declares a name with more open references than the limit on
// incoming references allows.
func TestGoSaveBindsMovedDeclarationsBesideAPopularName(t *testing.T) {
	dir := t.TempDir()
	write := func(name, src string) string {
		path := filepath.Join(dir, filepath.FromSlash(name))
		require.NoError(t, os.MkdirAll(filepath.Dir(path), 0o755))
		writeFile(t, path, src)
		return path
	}
	write("go.mod", "module example.com/app\n")
	write("fill/fill.go", "package fill\nfunc fill(v []any) {\n"+strings.Repeat("\tpick(v).Popular()\n", graph.MaxIncomingSourceCandidateRows+1)+"}\n")
	write("fill/one.go", "package fill\ntype one struct{}\nfunc (one) Popular() {}\ntype two struct{}\nfunc (two) Popular() {}\n")
	write("use/use.go", `package use
import "example.com/app/api"
type user struct{}
func (user) Popular() {}
func use(take func(any)) { take(api.Stay()) }
`)
	write("use/more.go", `package use
import "example.com/app/api"
func call() { api.Keep() }
func typed(k api.K) {}
func method(k api.K) { k.Do() }
`)
	const stay = "package api\nfunc Stay() int { return 1 }\n"
	const kept = "func Keep() {}\ntype K struct{}\nfunc (K) Do() {}\n"
	first, second := write("api/api.go", stay+kept), write("api/more.go", "package api\n")

	core, logs := observer.New(zap.InfoLevel)
	index := func(store graph.Store, logger *zap.Logger) *Indexer {
		reg := parser.NewRegistry()
		reg.Register(languages.NewGoExtractor())
		idx := New(store, reg, config.Default().Index, logger)
		_, err := idx.Index(dir)
		require.NoError(t, err)
		return idx
	}
	links := func(store graph.Store) (out []string) {
		for _, e := range store.AllEdges() {
			if e.FilePath == "use/more.go" {
				out = append(out, fmt.Sprintf("%s -%s-> %s :%d", e.From, e.Kind, e.To, e.Line))
			}
		}
		slices.Sort(out)
		return out
	}
	live := openTestSqlite(t)
	idx := index(live, zap.New(core))
	idx.resolver.SetLogger(zap.New(core))
	writeFile(t, first, stay)
	writeFile(t, second, "package api\n"+kept)
	_, err := idx.incrementalReindexWatcherPaths(dir, []string{first, second})
	require.NoError(t, err)

	passes := logs.FilterMessage("resolver: incremental files phases").All()
	require.NotEmpty(t, passes)
	for _, pass := range passes {
		assert.Equal(t, false, pass.ContextMap()["incoming_admission_refused"])
	}
	fresh := openTestSqlite(t)
	index(fresh, zap.NewNop())
	assert.Contains(t, links(fresh), "use/more.go::call -calls-> api/more.go::Keep :3")
	assert.Equal(t, links(fresh), links(live))
}
