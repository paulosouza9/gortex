package languages

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/parser"
)

// Every way to define a function in a type body, with KEY in place of the
// keyword. Each body calls scale, so a function that is not stored also loses
// its call.
const cppTypeBodySource = `int scale(int n) { return n * 3; }

namespace geo {
KEY Base {
 public:
  int id() const { return scale(1); }
};

KEY Circle : public Base {
 public:
  Circle(int r) : radius(r) { scale(2); }
  ~Circle() { scale(3); }
  Circle &operator=(const Circle &other) { scale(4); return *this; }
  int area() const { return scale(radius); }
  static int unit() { return scale(5); }
  template <typename T>
  T convert(T v) { return scale(v); }
  int later() const;

  KEY Rim {
   public:
    int length() const { return scale(6); }
  };

  Base origin;
  int radius = 1;
};

int Circle::later() const { return scale(7); }
}  // namespace geo
`

func extractCppTypeBody(t *testing.T, keyword string) *parser.ExtractionResult {
	t.Helper()
	res, err := NewCppExtractor().Extract("shapes.cc", []byte(strings.ReplaceAll(cppTypeBodySource, "KEY", keyword)))
	require.NoError(t, err)
	return res
}

// A struct is a class with another default access, so its functions, their
// calls and its scope have to be stored the same way.
func TestCppExtractor_StructMatchesClass(t *testing.T) {
	class, structure := extractCppTypeBody(t, "class"), extractCppTypeBody(t, "struct")

	for _, n := range structure.Nodes {
		if n.Kind == graph.KindType {
			assert.Equal(t, "struct", n.Meta["type_flavor"], n.ID)
			n.Meta["type_flavor"] = "class"
		}
	}
	assert.Equal(t, class.Nodes, structure.Nodes)
	assert.Equal(t, class.Edges, structure.Edges)
}

func TestCppExtractor_StructFunctionsAreMethods(t *testing.T) {
	for _, keyword := range []string{"class", "struct"} {
		t.Run(keyword, func(t *testing.T) {
			res := extractCppTypeBody(t, keyword)

			owners := map[string]string{}
			functions := map[string]int{}
			for _, n := range res.Nodes {
				switch n.Kind {
				case graph.KindMethod:
					owners[n.ID], _ = n.Meta["receiver"].(string)
					functions[n.Name]++
					assert.Equal(t, "geo", n.Meta["scope_ns"], n.ID)
				case graph.KindFunction:
					functions[n.Name]++
				}
			}
			assert.Equal(t, map[string]string{
				"shapes.cc::Base.id":          "Base",
				"shapes.cc::Circle.Circle":    "Circle",
				"shapes.cc::Circle.~Circle":   "Circle",
				"shapes.cc::Circle.operator=": "Circle",
				"shapes.cc::Circle.area":      "Circle",
				"shapes.cc::Circle.unit":      "Circle",
				"shapes.cc::Circle.convert":   "Circle",
				"shapes.cc::Circle.later":     "Circle",
				"shapes.cc::Rim.length":       "Rim",
			}, owners)
			assert.Equal(t, map[string]int{
				"scale": 1, "id": 1, "Circle": 1, "~Circle": 1, "operator=": 1,
				"area": 1, "unit": 1, "convert": 1, "later": 1, "length": 1,
			}, functions, "each function is stored once")

			members, callers := map[string]string{}, map[string]int{}
			for _, edge := range res.Edges {
				switch {
				case edge.Kind == graph.EdgeMemberOf:
					members[edge.From] = edge.To
				case edge.Kind == graph.EdgeCalls && edge.To == "unresolved::scale":
					callers[edge.From]++
				}
			}
			for id, owner := range owners {
				assert.Equal(t, "shapes.cc::"+owner, members[id], id)
				assert.Equal(t, 1, callers[id], "calls of %s", id)
			}

			circle := cppNodeByID(res)["shapes.cc::Circle"]
			require.NotNil(t, circle)
			assert.Equal(t, keyword, circle.Meta["type_flavor"])
			assert.Equal(t, "geo", circle.Meta["scope_ns"])
			assert.Equal(t, "Base", circle.Meta["scope_parent"])
		})
	}
}
