#!/bin/bash
# Compares the targets of Go calls before and after this branch with those the
# Go type checker finds, each time on a fresh index.
#   part 1: this repository
#   part 2: the pkg folder of Kubernetes
#   part 3: vet, lint and the tests around these calls
set -uo pipefail
main() {
  local part=${PART:-1} out=${RUNNER_TEMP:-/tmp}/calls
  local before=62e4b6beccc8d70fd0f3999365ae92fdef1376dc
  mkdir -p "$out/home"
  git log -2 --format='COUNTS this branch: %h %s'
  if [ "$part" = 3 ]; then tests "$out"; return $?; fi
  git worktree add -q --detach "$out/before" $before || return 2
  git -C "$out/before" log -1 --format='COUNTS before: %h %s'
  mkdir -p internal/calltruth
  cat > internal/calltruth/main.go <<'EOF_TRUTH'
// Command calltruth writes the target that the type checker finds for every
// selector call x.F(...) of the packages, and the types that implement each
// interface.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"go/ast"
	"go/types"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/tools/go/packages"
)

type row struct {
	F  string `json:"f"`
	L  int    `json:"l"`
	M  string `json:"m"`
	T  string `json:"t"`            // receiver type, or pkg:<path>
	X  string `json:"x"`            // receiver expression
	D  string `json:"d"`            // callee: file::Recv.Name, "ext", "" for a func value
	TD string `json:"td,omitempty"` // where the receiver's type is declared: file, "ext", "" unnamed
	I  bool   `json:"i,omitempty"`  // receiver is an interface
	P  bool   `json:"p,omitempty"`  // promoted through an embedded field
	V  bool   `json:"v,omitempty"`  // callee is a func-typed field
}

type implementation struct {
	Iface string `json:"iface"`
	Impl  string `json:"impl"`
}

func main() {
	root, out := os.Args[1], os.Args[2]
	pkgs, err := packages.Load(&packages.Config{Dir: root, Tests: true, Mode: packages.NeedName | packages.NeedFiles |
		packages.NeedCompiledGoFiles | packages.NeedSyntax | packages.NeedTypes | packages.NeedTypesInfo | packages.NeedImports}, os.Args[3:]...)
	if err != nil {
		panic(err)
	}
	f, err := os.Create(out)
	if err != nil {
		panic(err)
	}
	w := bufio.NewWriter(f)
	enc := json.NewEncoder(w)
	done := map[string]bool{}
	bad, calls := 0, 0
	type named struct {
		id  string
		typ *types.Named
	}
	var interfaces, concrete []named
	for _, p := range pkgs {
		for i, e := range p.Errors {
			if i == 0 && bad < 200 {
				fmt.Println("error in", p.ID, e)
			}
			bad++
		}
		at := func(o types.Object) string {
			if !o.Pos().IsValid() {
				return "ext"
			}
			rel, err := filepath.Rel(root, p.Fset.Position(o.Pos()).Filename)
			if err != nil || strings.HasPrefix(rel, "..") || strings.HasPrefix(rel, "vendor/") {
				return "ext"
			}
			return rel
		}
		if p.Types != nil {
			scope := p.Types.Scope()
			for _, name := range scope.Names() {
				object, ok := scope.Lookup(name).(*types.TypeName)
				if !ok || object.IsAlias() {
					continue
				}
				typ, ok := object.Type().(*types.Named)
				if !ok || at(object) == "ext" {
					continue
				}
				entry := named{at(object) + "::" + name, typ}
				if iface, ok := typ.Underlying().(*types.Interface); !ok {
					concrete = append(concrete, entry)
				} else if iface.NumMethods() > 0 {
					interfaces = append(interfaces, entry)
				}
			}
		}
		for _, file := range p.Syntax {
			name := p.Fset.Position(file.Package).Filename
			if done[name] {
				continue
			}
			done[name] = true
			rel, err := filepath.Rel(root, name)
			if err != nil || strings.HasPrefix(rel, "..") || strings.HasPrefix(rel, "vendor/") {
				continue
			}
			ast.Inspect(file, func(n ast.Node) bool {
				call, ok := n.(*ast.CallExpr)
				if !ok {
					return true
				}
				fun := ast.Unparen(call.Fun)
				if ix, ok := fun.(*ast.IndexExpr); ok {
					fun = ix.X
				}
				sel, ok := fun.(*ast.SelectorExpr)
				if !ok {
					return true
				}
				r := row{F: rel, L: p.Fset.Position(call.Pos()).Line, M: sel.Sel.Name, X: types.ExprString(sel.X)}
				if len(r.X) > 60 {
					r.X = r.X[:60]
				}
				if fn, ok := p.TypesInfo.Uses[sel.Sel].(*types.Func); ok {
					fn = fn.Origin()
					name := fn.Name()
					if recv := fn.Type().(*types.Signature).Recv(); recv != nil {
						rt := recv.Type()
						if ptr, ok := rt.(*types.Pointer); ok {
							rt = ptr.Elem()
						}
						if nt, ok := types.Unalias(rt).(*types.Named); ok {
							name = nt.Obj().Name() + "." + name
						}
					}
					if r.D = at(fn); r.D != "ext" {
						r.D += "::" + name
					}
				} else {
					r.V = true
				}
				calls++
				if id, ok := sel.X.(*ast.Ident); ok {
					if pn, ok := p.TypesInfo.Uses[id].(*types.PkgName); ok {
						r.T = "pkg:" + pn.Imported().Path()
						_ = enc.Encode(r)
						return true
					}
				}
				t := p.TypesInfo.TypeOf(sel.X)
				if t == nil {
					return true
				}
				if ptr, ok := types.Unalias(t).(*types.Pointer); ok {
					t = ptr.Elem()
				}
				r.I = types.IsInterface(t)
				if s := p.TypesInfo.Selections[sel]; s != nil {
					r.P = len(s.Index()) > 1
				}
				switch u := types.Unalias(t).(type) {
				case *types.Named:
					r.T, r.TD = u.Obj().Name(), at(u.Obj())
				case *types.TypeParam:
					r.T = u.Obj().Name()
				default:
					r.T = "~" + u.String()
					if len(r.T) > 60 {
						r.T = r.T[:60]
					}
				}
				_ = enc.Encode(r)
				return true
			})
		}
	}
	seen := map[implementation]bool{}
	for _, i := range interfaces {
		iface := i.typ.Underlying().(*types.Interface)
		for _, c := range concrete {
			pair := implementation{i.id, c.id}
			if !seen[pair] && (types.Implements(c.typ, iface) || types.Implements(types.NewPointer(c.typ), iface)) {
				seen[pair] = true
				_ = enc.Encode(pair)
			}
		}
	}
	if err := w.Flush(); err != nil {
		panic(err)
	}
	if err := f.Close(); err != nil {
		panic(err)
	}
	fmt.Println("COUNTS type checker: packages", len(pkgs), "files", len(done), "errors", bad, "selector calls", calls, "implementations", len(seen))
}
EOF_TRUTH
  cat > internal/indexer/dump_calls_test.go <<'EOF_DUMP'
//go:build !gortex_indexer_sharded || gortex_indexer_shard2

package indexer

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"
	"time"

	"go.uber.org/zap"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/parser"
	"github.com/zzet/gortex/internal/parser/languages"
)

// TestDumpCalls indexes the Go files of a folder from scratch and writes its
// types, methods and call links.
func TestDumpCalls(t *testing.T) {
	registry := parser.NewRegistry()
	registry.Register(languages.NewGoExtractor())
	cfg := config.Default().Index
	cfg.Workers = 3
	g := graph.New()
	idx := New(g, registry, cfg, zap.NewNop())
	began := time.Now()
	if _, err := idx.Index(os.Getenv("DUMP_ROOT")); err != nil {
		t.Fatal(err)
	}
	took := time.Since(began)
	kinds, total := map[string]int{}, 0
	for _, e := range g.AllEdges() {
		kinds[string(e.Kind)]++
		total++
	}
	names := make([]string, 0, len(kinds))
	for kind := range kinds {
		names = append(names, fmt.Sprintf("%s %d", kind, kinds[kind]))
	}
	sort.Strings(names)
	fmt.Printf("INDEXED in %.1f s: %d nodes, %d links: %s\n", took.Seconds(), len(g.AllNodes()), total, strings.Join(names, ", "))
	if os.Getenv("DUMP_OUT") == "" {
		return
	}
	f, err := os.Create(os.Getenv("DUMP_OUT"))
	if err != nil {
		t.Fatal(err)
	}
	w := bufio.NewWriterSize(f, 1<<20)
	enc := json.NewEncoder(w)
	for _, n := range g.AllNodes() {
		if n.Kind == graph.KindType || n.Kind == graph.KindInterface || n.Kind == graph.KindMethod {
			_ = enc.Encode([]any{"node", n.ID, string(n.Kind), n.Name})
		}
	}
	for _, e := range g.AllEdges() {
		if e.Kind != graph.EdgeCalls {
			continue
		}
		receiver, _ := e.Meta["receiver_type"].(string)
		name := e.To[strings.LastIndexAny(e.To, ".:")+1:]
		_ = enc.Encode([]any{e.FilePath, e.Line, "calls", name, e.To, receiver, e.Origin, e.From})
	}
	if err := w.Flush(); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

// TestExtractCost extracts every Go file of a folder, one after the other.
func TestExtractCost(t *testing.T) {
	type source struct {
		path string
		text []byte
	}
	var files []source
	bytes := 0
	root := os.Getenv("DUMP_ROOT")
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || !strings.HasSuffix(path, ".go") {
			return err
		}
		text, err := os.ReadFile(path)
		rel, _ := filepath.Rel(root, path)
		files = append(files, source{rel, text})
		bytes += len(text)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	extractor := languages.NewGoExtractor()
	for round := range 4 {
		runtime.GC()
		var before, after runtime.MemStats
		runtime.ReadMemStats(&before)
		began := time.Now()
		for _, f := range files {
			if _, err := extractor.Extract(f.path, f.text); err != nil {
				t.Fatal(f.path, err)
			}
		}
		took := time.Since(began)
		runtime.ReadMemStats(&after)
		fmt.Printf("EXTRACTED round %d: %d files, %d MB in %.2f s, %d MB allocated in %d allocations\n", round, len(files), bytes>>20,
			took.Seconds(), (after.TotalAlloc-before.TotalAlloc)>>20, after.Mallocs-before.Mallocs)
	}
}
EOF_DUMP
  cat > "$out/counts.py" <<'EOF_COUNTS'
# usage: counts.py [--rows] <truth> <before> <after> <source root> [prefix [file:line ...]]
# Compares the call links of two versions with the targets the type checker
# finds. The prefix is where the indexed folder lies in the checked module.
import collections, functools, json, os, random, re, sys

only_rows = sys.argv[1] == '--rows'
if only_rows:
    del sys.argv[1]
truth_file, before_file, after_file, root = sys.argv[1:5]
pre = sys.argv[5] if len(sys.argv) > 5 else ''
module_root = root[:-len(pre)].rstrip('/') if pre else root
module = re.search(r'^module (\S+)', open(module_root + '/go.mod').read(), re.M).group(1)
module += '/' + pre.rstrip('/') if pre else ''


def say(*text):
    print('COUNTS', *text)


truth, implements = collections.defaultdict(dict), collections.defaultdict(set)


def by_folder(id):
    file, name = id.split('::')[0], id.split('::')[-1]
    return (file.rsplit('/', 1)[0] if '/' in file else '') + '::' + name.split('[')[0]


for line in open(truth_file):
    r = json.loads(line)
    if 'iface' in r:
        if r['iface'].startswith(pre) and r['impl'].startswith(pre):
            implements[r['iface'][len(pre):]].add(by_folder(r['impl'][len(pre):]))
        continue
    if not r['f'].startswith(pre):
        continue
    if r['d'] and r['d'] != 'ext':
        r['d'] = r['d'][len(pre):] if r['d'].startswith(pre) else 'ext'
    declared = r.get('td', '')
    if declared and declared != 'ext':
        r['td'] = declared[len(pre):] if declared.startswith(pre) else 'ext'
    truth[(r['f'][len(pre):], r['l'], r['m'])][(r['d'], r['t'])] = r


def load(file):
    links, types = collections.defaultdict(list), {}
    for line in open(file):
        r = json.loads(line)
        if r[0] == 'node':
            types[r[1]] = r[2]
        elif len(r) > 7 and r[2] == 'calls':
            links[(r[7], r[0], r[1], r[3])].append(r)
    return links, types


def outside(to):
    return to.startswith(('external::', 'external-call::', 'stdlib::', 'dep::', 'builtin::', 'module::')) or '::stdlib::' in to or '::builtin::' in to


def verdict(to, t):
    if 'unresolved::' in to:
        return 'none'
    if outside(to):
        return 'right' if t['d'] == 'ext' else 'wrong'
    if to == t['d']:
        return 'right'
    if t.get('i') and t['d'] not in ('', 'ext') and by_folder(to.rsplit('.', 1)[0]) in implements[t.get('td', '') + '::' + t['t']]:
        return 'impl'
    return 'wrong'


def judged(links):
    out = {}
    for key, rows in links.items():
        ts = truth.get(key[1:])
        if len(rows) != 1 or not ts or len(ts) != 1:
            continue
        t = next(iter(ts.values()))
        if t['d'] == '' and t['t'].startswith('pkg:'):
            continue  # a conversion or a package variable
        out[key] = (rows[0], t)
    return out


def owner(id):
    name = id.split('::')[-1]
    return name.split('.')[0] if '.' in name else ''


def cause(r, t):
    if t['t'].startswith('pkg:'):
        return 'a function of a package, x.F()'
    if t.get('v'):
        return 'a field or variable that holds a function'
    if not r[5]:
        if owner(r[7]) and owner(r[4]) == owner(r[7]):
            return "receiver's type unknown: the calling method's own type was taken"
        return "receiver's type unknown: some method of that name was taken"
    if r[5] != t['t']:
        return "wrong receiver type recorded"
    if t.get('td') == 'ext':
        return "receiver's type is from outside the repository"
    if t.get('i'):
        return 'a call through an interface of the repository, bound to a type without its methods'
    if t.get('p'):
        return 'a method of an embedded type'
    if t.get('td', '') == '':
        return 'unnamed type or type parameter'
    return "another type's method, though the receiver's type is known"


before_links, _ = load(before_file)
after_links, _ = load(after_file)
before, after = judged(before_links), judged(after_links)
if only_rows:
    for key in sorted(set(before) | set(after)):
        r, n = before.get(key), after.get(key)
        t = (n or r)[1]
        if not r or not n or r[0][4] != n[0][4]:
            print(key[1], key[2], t['x'], key[3], r and r[0][4], n and n[0][4], t['d'], t['t'], t.get('td', ''), 'interface' if t.get('i') else '', n and n[0][6], sep='\t')
    sys.exit()
say(f'calls with one known target: before {len(before)}, after {len(after)}; all call links: before {sum(map(len, before_links.values()))}, after {sum(map(len, after_links.values()))}')
for name, links in (('before', before), ('after', after)):
    n = collections.Counter(verdict(r[4], t) for r, t in links.values())
    say(f"{name:6} right {n['right']} wrong {n['wrong']} unresolved {n['none']} interface to an implementation {n['impl']}")

moves, examples = collections.Counter(), collections.defaultdict(list)
for key, (r, t) in before.items():
    if key not in after:
        moves['no such link any more'] += 1
        continue
    n = after[key][0]
    a, b = verdict(r[4], t), verdict(n[4], t)
    if n[4] != r[4]:
        moves[a + ' -> ' + b] += 1
        examples[a + ' -> ' + b].append((key, r, n, t))
moves['new link'] = sum(key not in before for key in after)
say('moves', dict(sorted(moves.items())))


def show(label, chosen):
    for key, r, n, t in chosen:
        say(f"     {label} {key[1]}:{key[2]} {t['x']}.{key[3]} | was {r[4]} | now {n[4]} | right {t['d']} (receiver {t['t']})")


random.seed(4)
for name, links in (('before', before), ('after', after)):
    causes, chosen = collections.Counter(), collections.defaultdict(list)
    for key, (r, t) in links.items():
        if verdict(r[4], t) == 'wrong':
            why = cause(r, t)
            causes[why] += 1
            chosen[why].append((key, r, after.get(key, (r, t))[0], t))
    say(f'why links are wrong, {name}:')
    for why, n in causes.most_common():
        say(f'   {n:7} {why}')
        show('e.g.', random.sample(chosen[why], min(3, n)))
for move in ('right -> none', 'right -> wrong', 'right -> impl', 'none -> wrong', 'impl -> wrong', 'wrong -> wrong', 'wrong -> impl'):
    if examples[move]:
        say(f'{move}: {len(examples[move])}')
        show('e.g.', random.sample(examples[move], min(12 if move.endswith('wrong') or move == 'right -> none' else 4, len(examples[move]))))


# What happens to calls whose true target lies in the repository.
@functools.lru_cache(None)
def source(file):
    return open(f'{root}/{file}', errors='replace').read().split('\n')


@functools.lru_cache(None)
def functions(folder):
    out, path = {}, os.path.join(root, folder)
    if not os.path.isdir(path):
        return out
    for name in os.listdir(path):
        if name.endswith('.go'):
            text = open(os.path.join(path, name), errors='replace').read()
            for m in re.finditer(r'^func (\w+)(\[[^\]]*\])?(\((?:[^()]|\([^()]*\))*\))\s*([^{\n]*)', text, re.M):
                out[m.group(1)] = (bool(m.group(2)), m.group(4).strip())
            for m in re.finditer(r'^func (\w+)\(\n(?:\t.*\n)*?\) ?([^{\n]*)\{', text, re.M):
                out[m.group(1)] = (False, m.group(2).strip())
    return out


@functools.lru_cache(None)
def imports(file):
    out = {}
    for alias, path in re.findall(r'^(?:import|\t)\s*([\w.]+)?\s*"([\w./-]+)"', '\n'.join(source(file)), re.M):
        out[alias or re.sub(r'^v\d+$', '', path.split('/')[-1]) or path.split('/')[-2]] = path
    return out


def form(key, t):
    file, line, _ = key
    x, text = t['x'], source(file)
    if not re.match(r'^\w+$', x):
        if re.match(r'^\w+\(', x) and x.endswith(')'):
            return 'f().M()'
        if x.endswith(')'):
            return 'a.F().M()'
        return 'a.b.M()' if re.match(r'^[\w.]+$', x) else 'another expression'
    for j in range(line - 1, max(-1, line - 3000), -1):
        s = text[j] if j < len(text) else ''
        m = re.search(r'(?:^|[\s{(;])((?:\w+, *)*' + x + r'(?:, *\w+)*) *(:=|=)(?!=) *(.*)', s)
        if m and (j < line - 1 or s.index(m.group(0)) < max(s.find(x + '.'), 0)):
            names, value = [n.strip() for n in m.group(1).split(',')], m.group(3).strip()
            if value.startswith('range '):
                return 'range variable'
            if m.group(2) == '=':
                return 'plain assignment'
            if value.startswith('func'):
                return 'function literal'
            plain, qualified = re.match(r'^(\w+)\(', value), re.match(r'^(\w+)\.(\w+)\(', value)
            if plain or qualified and qualified.group(1) in imports(file):
                folder, name, where = os.path.dirname(file), plain and plain.group(1), 'the same package'
                if not plain:
                    path, name, where = imports(file)[qualified.group(1)], qualified.group(2), 'another package'
                    if path != module and not path.startswith(module + '/'):
                        return 'x := result of a function from outside'
                    folder = path[len(module):].strip('/')
                found = functions(folder).get(name)
                if not found:
                    return f'x := F() of {where}, not found by this script'
                if found[0]:
                    return f'x := result of a generic function of {where}'
                results = found[1].strip()
                results = [p.strip().split(' ')[-1] for p in results.strip('()').split(',')] if results.startswith('(') else [results] if results else []
                i = names.index(x)
                result = re.sub(r'^[*\s]*(\w+\.)?', '', results[i]) if i < len(results) else ''
                same = re.sub(r'\[.*', '', result) == t['t']
                return f'x := result of a function of {where}' + ('' if same else ', type spelled differently')
            if qualified or re.match(r'^[\w.]+\(', value):
                return 'x := result of a method'
            if '[' in value[:40]:
                return 'index or map value'
            return 'another value'
        if s.startswith('func '):
            if re.search(r'[(,] *' + x + r'[ ,]', s):
                return 'parameter'
            break
    return 'declared elsewhere (package variable, closure, more than one line)'


def state(r, t):
    if t['d'] in ('', 'ext'):
        return 'outside'
    if 'unresolved::' in r[4] or outside(r[4]):
        return 'missing'
    return 'right' if r[4] == t['d'] else 'interface' if t.get('i') else 'wrong'


def linked(r):
    return 'linked' if 'unresolved::' not in r[4] and not outside(r[4]) else 'not linked'


inside, beyond, lost, lost_examples = collections.Counter(), collections.Counter(), collections.Counter(), collections.defaultdict(list)
for key, (r, t) in before.items():
    if key not in after:
        continue
    n = after[key][0]
    a, b = state(r, t), state(n, t)
    if a == 'outside':
        beyond[linked(r), linked(n)] += 1
        continue
    inside[a, b] += 1
    if (a, b) == ('right', 'missing'):
        try:
            why = form(key[1:], t)
        except Exception as error:
            why = 'script error ' + type(error).__name__
        lost[why] += 1
        lost_examples[why].append((key, r, n, t))
right = sum(n for (a, _), n in inside.items() if a == 'right')
say('true target in the repository:')
for (a, b), n in sorted(inside.items()):
    say(f'   {a:9} -> {b:9} {n:8}')
say(f"   right before and still right {inside['right', 'right']}")
say(f"   right before and now missing {inside['right', 'missing']} = {100 * inside['right', 'missing'] / max(right, 1):.2f}% of {right}")
say(f"   right before and now at another target {inside['right', 'wrong'] + inside['right', 'interface']}")
say(f"   wrong before and now gone {inside['wrong', 'missing'] + inside['wrong', 'right'] + inside['wrong', 'interface']}, of these now right {inside['wrong', 'right']}")
say(f"   newly right {sum(n for (a, b), n in inside.items() if b == 'right' and a != 'right')}")
say('true target outside the repository, linked to one of its symbols before and after:', {a + ' -> ' + b: n for (a, b), n in sorted(beyond.items())})
say('right before and now missing, by form:')
random.seed(5)
for why, n in lost.most_common(20):
    say(f'   {n:6} {why}')
    show('e.g.', random.sample(lost_examples[why], min(2, n)))
for place in sys.argv[6:]:
    file, line = place.rsplit(':', 1)
    for key in sorted(set(before) | set(after)):
        if key[1] == file and key[2] == int(line):
            r, n = before.get(key), after.get(key)
            say('place', place, key[3], '| before', r and r[0][4], '| after', n and n[0][4], '| right', (n or r)[1]['d'])
EOF_COUNTS
  cat > "$out/measure.py" <<'EOF_MEASURE'
import resource, subprocess, sys, time
began = time.time()
code = subprocess.run(sys.argv[1:]).returncode
usage = resource.getrusage(resource.RUSAGE_CHILDREN)
print(f'MEASURED {time.time() - began:.1f} s, {usage.ru_utime + usage.ru_stime:.1f} s of processor time, {usage.ru_maxrss >> 10} MB at most, exit {code}', flush=True)
EOF_MEASURE
  cp internal/indexer/dump_calls_test.go "$out/before/internal/indexer/"
  local root module prefix= places=
  if [ "$part" = 1 ]; then
    root=$out/corpus module=$out/corpus
    mkdir -p "$root"
    git archive fe29c9091bcb81da926c085134a23d1ef751f8d8 | tar -x -C "$root" || return 2
    places="internal/indexer/output_generation_authority_test.go:974 internal/search/trigram/trigram_test.go:35"
  else
    root=$out/kubernetes/pkg module=$out/kubernetes prefix=pkg/
    git init -q "$module" || return 2
    git -C "$module" fetch -q --depth 1 https://github.com/kubernetes/kubernetes 9edcffcde5595e8a5b1a35f88c421764e575afce || return 2
    git -C "$module" checkout -q --detach FETCH_HEAD || return 2
  fi
  local flags=(-tags=gortex_indexer_sharded,gortex_indexer_shard2) began=$SECONDS name
  (cd "$out/before" && go test -c -o "$out/before.test" "${flags[@]}" ./internal/indexer) || return 3
  go test -c -o "$out/after.test" "${flags[@]}" ./internal/indexer || return 3
  go build -o "$out/truth" ./internal/calltruth || return 3
  echo "COUNTS built in $((SECONDS - began)) s"

  run() { # <before|after> <test> [output]: prints the time and the largest memory use
    local folder=$PWD/internal/indexer
    if [ "$1" = before ]; then folder=$out/before/internal/indexer; fi
    (cd "$folder" && env HOME="$out/home" DUMP_ROOT="$root" DUMP_OUT="${3:-}" python3 -I "$out/measure.py" \
      "$out/$1.test" -test.run "^$2\$" -test.timeout 40m 2>&1) | grep -E '^(INDEXED|EXTRACTED|MEASURED|FAIL|panic)|_test.go' | sed "s/^/COUNTS $1: /"
  }
  run before TestDumpCalls "$out/before.jsonl"
  for name in after after before before after; do
    if [ -e "$out/$name.jsonl" ]; then run $name TestDumpCalls; else run $name TestDumpCalls "$out/$name.jsonl"; fi
  done
  for name in before after after before; do run $name TestExtractCost; done

  began=$SECONDS
  if [ "$part" = 1 ]; then name=./...; else name=./pkg/...; fi
  (cd "$module" && GOMEMLIMIT=11GiB "$out/truth" "$module" "$out/truth.jsonl" "$name") || return 4
  echo "COUNTS type checker ran for $((SECONDS - began)) s"
  # shellcheck disable=SC2086 # the places are separate arguments
  python3 -I "$out/counts.py" "$out/truth.jsonl" "$out/before.jsonl" "$out/after.jsonl" "$root" "$prefix" $places
  echo "COUNTS changed rows, compressed:"
  python3 -I "$out/counts.py" --rows "$out/truth.jsonl" "$out/before.jsonl" "$out/after.jsonl" "$root" "$prefix" | xz -9 | base64 -w 3000 | sed 's/^/ROWS /'
}

tests() {
  local out=$1 failed=0 list
  list=$(git diff --name-only --diff-filter=d f322a45102e9a0be4734b70117e4d3c7ac703e3f HEAD -- '*.go')
  # shellcheck disable=SC2086 # one argument per file
  echo "TESTS not formatted: $(gofmt -l $list | tr '\n' ' ')"
  local packages=(./internal/resolver ./internal/indexer ./internal/parser/languages ./internal/graph)
  go vet "${packages[@]}" && echo "TESTS vet passed" || { echo "TESTS vet failed"; failed=1; }
  local lint=golangci-lint-2.14.0-linux-amd64
  curl -sSfL "https://github.com/golangci/golangci-lint/releases/download/v2.14.0/$lint.tar.gz" | tar -xz -C "$out"
  "$out/$lint/golangci-lint" run --timeout=20m "${packages[@]}" 2>&1 | tail -40 | sed 's/^/TESTS lint: /'
  local race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
  show() { grep -E '^ *--- FAIL|^(ok|FAIL|panic|fatal)|DATA RACE|_test.go:[0-9]+:' | grep -v 'store_sqlite: ' | cut -c1-500 | tail -60 | sed 's/^/TESTS /'; }
  go test "${race[@]}" -count=1 -timeout 30m ./internal/resolver ./internal/parser/languages ./internal/graph 2>&1 | show
  go test "${race[@]}" -count=1 -timeout 30m ./internal/indexer -run 'GoSave|GoMethodCall|GoExternalInterface|GoReceiver|IncrementalMultiFileBatch|IncrementalMutations|MatchesWholeIndex|MatchWholeIndex|Dataflow|KindParity|Extractor|Rebinds' 2>&1 | show
  return $failed
}
main
exit $?
