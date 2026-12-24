//go:build !gortex_indexer_sharded || gortex_indexer_shard2

package indexer

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"go.uber.org/zap"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/graph/store_sqlite"
	"github.com/zzet/gortex/internal/parser"
	"github.com/zzet/gortex/internal/parser/languages"
)

func TestZZCppBench(t *testing.T) {
	dir := os.Getenv("CPP_BENCH_DIR")
	if dir == "" {
		t.Skip()
	}
	reg := parser.NewRegistry()
	languages.RegisterAll(reg)
	db := filepath.Join(t.TempDir(), "g.db")
	st, err := store_sqlite.Open(db)
	require.NoError(t, err)
	idx := New(st, reg, config.Default().Index, zap.NewNop())
	start := time.Now()
	_, err = idx.Index(dir)
	require.NoError(t, err)
	idx.ResolveAll()
	took := time.Since(start)
	kinds := map[graph.NodeKind]int{}
	for _, n := range st.AllNodes() {
		kinds[n.Kind]++
	}
	edges, unresolved := 0, 0
	for _, e := range st.AllEdges() {
		edges++
		if len(e.To) > 12 && e.To[:12] == "unresolved::" {
			unresolved++
		}
	}
	require.NoError(t, st.Close())
	fi, err := os.Stat(db)
	require.NoError(t, err)
	t.Logf("BENCH seconds=%.1f methods=%d functions=%d types=%d edges=%d unresolved=%d db_mb=%.1f", took.Seconds(), kinds[graph.KindMethod], kinds[graph.KindFunction], kinds[graph.KindType], edges, unresolved, float64(fi.Size())/1e6)
}
