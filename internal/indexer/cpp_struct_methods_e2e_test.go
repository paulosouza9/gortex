//go:build !gortex_indexer_sharded || gortex_indexer_shard2

package indexer

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/graph"
)

// While the functions of a struct were missing from the graph, circle.area()
// was bound to the only area left, the one of the unrelated class.
func TestCppStructMethodCallsStayOffAnotherClass(t *testing.T) {
	g := indexFixture(t, map[string]string{
		"shapes.cc": `int scale(int n) { return n * 3; }

struct Circle {
  int area() const { return scale(radius); }
  int radius = 1;
};

class Square {
 public:
  int area() const { return scale(side); }
  int side = 1;
};

int of_circle(const Circle& circle) { return circle.area(); }
int of_square(const Square& square) { return square.area(); }
`,
	})

	area := g.GetNode("shapes.cc::Circle.area")
	require.NotNil(t, area, "Circle::area is not in the graph")
	assert.Equal(t, graph.KindMethod, area.Kind)
	assert.Equal(t, 4, area.StartLine)

	var callers []string
	for _, e := range g.GetInEdges("shapes.cc::scale") {
		if e.Kind == graph.EdgeCalls {
			callers = append(callers, e.From)
		}
	}
	assert.ElementsMatch(t, []string{"shapes.cc::Circle.area", "shapes.cc::Square.area"}, callers)

	for _, e := range g.GetOutEdges("shapes.cc::of_circle") {
		if e.Kind == graph.EdgeCalls {
			t.Logf("of_circle calls %s (%s)", e.To, e.Origin)
			assert.NotEqual(t, "shapes.cc::Square.area", e.To)
		}
	}
	for _, e := range g.GetOutEdges("shapes.cc::of_square") {
		if e.Kind == graph.EdgeCalls {
			t.Logf("of_square calls %s (%s)", e.To, e.Origin)
			assert.NotEqual(t, "shapes.cc::Circle.area", e.To)
		}
	}
}
