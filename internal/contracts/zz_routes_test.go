package contracts

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"testing"
	"time"
)

func TestZZRealRepos(t *testing.T) {
	root := os.Getenv("ZZ_ROOT")
	var out []string
	files, bytes := 0, 0
	type f struct {
		rel string
		src []byte
	}
	var all []f
	_ = filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		switch filepath.Ext(p) {
		case ".ts", ".tsx", ".js", ".jsx":
			b, _ := os.ReadFile(p)
			rel, _ := filepath.Rel(root, p)
			all = append(all, f{rel, b})
			files++
			bytes += len(b)
		}
		return nil
	})
	h := &HTTPExtractor{}
	start := time.Now()
	for _, x := range all {
		for _, c := range h.Extract(x.rel, x.src, nil, nil) {
			out = append(out, fmt.Sprintf("%s %s %s:%d", c.Role, c.ID, c.FilePath, c.Line))
		}
	}
	el := time.Since(start)
	sort.Strings(out)
	w, _ := os.Create(os.Getenv("ZZ_OUT"))
	for _, l := range out {
		fmt.Fprintln(w, l)
	}
	w.Close()
	fmt.Printf("ZZ %s files=%d bytes=%d contracts=%d extract=%s\n", filepath.Base(root), files, bytes, len(out), el)
}
