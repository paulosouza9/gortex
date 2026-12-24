package contracts

import (
	"path/filepath"
	"sort"
	"strings"

	"github.com/zzet/gortex/internal/parser"
	sitter "github.com/zzet/gortex/internal/parser/tsitter"
	"github.com/zzet/gortex/internal/parser/tsitter/javascript"
	"github.com/zzet/gortex/internal/parser/tsitter/tsx"
	"github.com/zzet/gortex/internal/parser/tsitter/typescript"
)

// jsComments tells whether a position of a JavaScript or TypeScript file is in
// a comment. The route patterns run over the text of the whole file, so an
// example in a doc comment or a route that was commented out matches them too.
//
// Finding comments in the text alone goes wrong on `//` or `/*` in a string, a
// template, a regular expression or JSX text. So the file is parsed, but only
// when the text in front of a match allows a comment there at all, and once.
type jsComments struct {
	filePath string
	text     string
	parsed   bool
	spans    []byteSpan // in source order, never overlapping
}

type byteSpan struct{ start, end int }

// newJSComments returns nil for other languages; a nil *jsComments contains
// nothing.
func newJSComments(filePath, lang, text string) *jsComments {
	if lang != "typescript" && lang != "javascript" {
		return nil
	}
	return &jsComments{filePath: filePath, text: text}
}

// contains reports whether the byte at offset is inside a comment.
func (c *jsComments) contains(offset int) bool {
	if c == nil || !c.parsed && !commentPossibleAt(c.text, offset) {
		return false
	}
	if !c.parsed {
		c.parsed = true
		c.spans = jsCommentSpans(c.filePath, []byte(c.text))
	}
	i := sort.Search(len(c.spans), func(i int) bool { return c.spans[i].end > offset })
	return i < len(c.spans) && c.spans[i].start <= offset
}

// commentPossibleAt is false only if no comment can cover offset: there is no
// `//` before it on its line, and the last `/*` before it is closed.
func commentPossibleAt(text string, offset int) bool {
	before := text[:offset]
	if strings.Contains(before[strings.LastIndexByte(before, '\n')+1:], "//") {
		return true
	}
	opened := strings.LastIndex(before, "/*")
	return opened >= 0 && !strings.Contains(before[opened+2:], "*/")
}

// jsCommentSpans parses src and returns its comments.
func jsCommentSpans(filePath string, src []byte) []byteSpan {
	grammar := javascript.GetLanguage()
	switch strings.ToLower(filepath.Ext(filePath)) {
	case ".ts":
		grammar = typescript.GetLanguage()
	case ".tsx":
		grammar = tsx.GetLanguage()
	}
	tree, err := parser.ParseFile(src, grammar)
	if err != nil || tree == nil {
		return nil
	}
	defer tree.Close()

	var spans []byteSpan
	var walk func(*sitter.Node)
	walk = func(n *sitter.Node) {
		if n.Type() == "comment" {
			spans = append(spans, byteSpan{int(n.StartByte()), int(n.EndByte())})
			return
		}
		for child := range n.NamedChildren() {
			walk(child)
		}
	}
	walk(tree.RootNode())
	return spans
}
