package resolver

import (
	"encoding/json"
	"maps"
	"slices"
	"strings"

	"github.com/zzet/gortex/internal/graph"
)

// A Go method call depends on more than the name it calls: the methods and
// embedded types of its receiver's type, the declared type of a field, the
// result of a function and, through an interface, every type that has its
// methods. An edit can change these in a file the call does not name, so the
// calls it can move are decided again, as a whole index would decide them.

// goDeclaration is what a call elsewhere can depend on in one declaration.
type goDeclaration struct {
	kind           graph.NodeKind
	receiver, name string
	repo, path     string
	methods        []string // of an interface
	embeds         []string
	detail         string // differs when a call can bind differently
	moved          bool   // added or removed
}

// goDeclarations reads the Go declarations of one file's surface.
func goDeclarations(surface DeclarationSurface) map[string]goDeclaration {
	out := map[string]goDeclaration{}
	for _, digests := range surface {
		for _, digest := range strings.Split(digests, "\x1e") {
			parts := strings.Split(digest, "\x1f")
			if len(parts) != 12 || parts[5] != "go" {
				continue
			}
			kind := graph.NodeKind(parts[1])
			switch kind {
			case graph.KindMethod, graph.KindFunction, graph.KindField, graph.KindType, graph.KindInterface:
			default:
				continue
			}
			var meta map[string]any
			_ = json.Unmarshal([]byte(parts[11]), &meta)
			text := func(key string) string { s, _ := meta[key].(string); return s }
			d := goDeclaration{
				kind: kind, receiver: stripGoTypeArgs(text("receiver")), name: parts[2], repo: parts[6],
				methods: metaStrings(meta, "methods"), embeds: metaStrings(meta, graph.MetaEmbeds),
			}
			switch kind {
			case graph.KindFunction:
				d.detail = strings.Join(metaStrings(meta, graph.MetaResultTypes), ",")
			case graph.KindField:
				d.detail = text("field_type") + "\x00" + text(graph.MetaFieldTypeImport)
			case graph.KindType, graph.KindInterface:
				d.detail = strings.Join(d.methods, ",") + "\x00" + strings.Join(d.embeds, ",")
			}
			out[string(kind)+"\x00"+d.receiver+"\x00"+d.name] = d
		}
	}
	return out
}

// goReopen collects the calls to decide again.
type goReopen struct {
	r       *Resolver
	inFiles map[string]bool // the edited files, whose calls the pass resolves
	seen    map[graph.EdgeIdentity]bool
	edges   []*graph.Edge
	batch   []graph.EdgeReindex
	// files are the Go files of each directory, declared the methods of the
	// packages read, by type.
	files    map[string][]string
	declared map[string]map[string][]string
}

// reopenGoCallsLocked unbinds the Go method calls the edit of paths can move
// and returns them with the unresolved ones it can bind, but for those in
// paths. It compares the files with prior evidence (SetPriorDeclarations),
// deleted ones included.
func (r *Resolver) reopenGoCallsLocked(paths []string) []*graph.Edge {
	r.goReopened = nil
	if len(r.priorDeclarations) == 0 {
		return nil
	}
	o := &goReopen{r: r, inFiles: map[string]bool{}, seen: map[graph.EdgeIdentity]bool{}}
	for _, path := range paths {
		o.inFiles[path] = true
	}
	var files []string
	for _, path := range slices.Sorted(maps.Keys(r.priorDeclarations)) {
		if strings.HasSuffix(path, ".go") {
			files = append(files, path)
		}
	}
	current := r.graph.GetFileNodesByPaths(files)
	changed := map[string][]goDeclaration{} // by repository
	for _, path := range files {
		before, after := goDeclarations(r.priorDeclarations[path]), goDeclarations(DeclarationSurfaceOf(current[path]))
		add := func(d goDeclaration) {
			d.path = path
			changed[d.repo] = append(changed[d.repo], d)
		}
		for key, d := range after {
			prior, had := before[key]
			d.moved = !had
			if !had || prior.detail != d.detail {
				add(d)
			}
			if had && prior.detail != d.detail {
				add(prior)
			}
		}
		for key, d := range before {
			if _, still := after[key]; !still {
				d.moved = true
				add(d)
			}
		}
	}
	for _, repo := range slices.Sorted(maps.Keys(changed)) {
		o.changes(repo, changed[repo])
	}
	if len(o.batch) > 0 && !r.applyReindexEdges(o.batch) {
		return nil
	}
	return o.edges
}

// changes reopens the calls the changed declarations of one repository can
// move. Its reads grow with the depth of embedding, not with the files.
func (o *goReopen) changes(repo string, changed []goDeclaration) {
	if o.r.goReopened == nil {
		o.r.goReopened = map[string]struct{}{}
	}
	types := map[string]bool{}    // IDs of those whose methods or fields changed
	fields := map[string]bool{}   // with another type
	results := map[string]bool{}  // functions with another result
	existing := map[string]bool{} // types added or removed
	moved := map[string]bool{}    // methods some type gained or lost
	names := map[string]bool{}    // methods an interface call can move for
	resultIn := map[string]bool{} // directory and name of the functions
	var lookup, embeds []string
	inDir := map[string]bool{} // directory and name of the types
	use := func(d goDeclaration, name string) {
		types[d.path+"::"+name] = true // one the edit removed has no node
		inDir[filePathDir(d.path)+"\x00"+name] = true
		lookup = append(lookup, name)
	}
	for _, d := range changed {
		switch d.kind {
		case graph.KindMethod:
			use(d, d.receiver)
			moved[d.name] = true
		case graph.KindField:
			use(d, d.receiver)
			fields[d.name] = true
		case graph.KindFunction:
			results[d.name] = true
			resultIn[filePathDir(d.path)+"\x00"+d.name] = true
		default:
			use(d, d.name)
			if d.moved {
				existing[d.name] = true
			}
			for _, m := range d.methods {
				moved[m] = true
			}
			embeds = append(embeds, d.embeds...)
		}
	}
	for i, name := range embeds { // spelled as in graph.MetaEmbeds
		embeds[i] = name[strings.LastIndexByte(name, '.')+1:]
	}
	var embedded []string
	declared := o.typesNamed(slices.Concat(lookup, embeds), repo)
	for _, name := range embeds {
		for _, n := range declared[name] {
			embedded = append(embedded, n.ID)
		}
	}
	for _, id := range o.methods(embedded, repo) {
		moved[goMemberName(id)] = true
	}

	// The changed types' methods, and those of the types that embed them.
	for _, name := range lookup {
		for _, n := range declared[name] {
			if inDir[filePathDir(n.FilePath)+"\x00"+name] {
				types[n.ID] = true
			}
		}
	}
	owners := slices.Sorted(maps.Keys(types))
	visited := map[string]bool{}
	var methods []string
	for depth := 0; depth < maxGoEmbedDepth && len(owners) > 0; depth++ {
		methods = append(methods, o.methods(owners, repo)...)
		for _, id := range owners { // a saved file's type is not linked again yet
			owners = append(owners, graph.UnresolvedNameCandidateIDsForName(id[strings.LastIndex(id, "::")+2:], repo)...)
		}
		var next []string
		for _, id := range o.members(owners, graph.EdgeComposes, graph.EdgeExtends, graph.EdgeAliases) {
			if !visited[id] {
				visited[id] = true
				next = append(next, id)
			}
		}
		owners = next
	}
	for _, id := range methods {
		names[goMemberName(id)] = true
	}
	maps.Copy(names, moved)

	// Calls of these names: bound to one of the methods, or still unresolved.
	var targets []string
	callable := o.named(slices.Collect(maps.Keys(names)), repo)
	for name := range names {
		targets = append(targets, graph.UnresolvedNameCandidateIDsForName(name, repo)...)
		for _, n := range callable[name] {
			if n.Kind == graph.KindMethod {
				targets = append(targets, n.ID)
			}
		}
	}
	if len(targets) > 0 {
		for id, edges := range o.r.graph.GetInEdgesByNodeIDs(targets) {
			name := goMemberName(id)
			for _, e := range edges {
				receiver := edgeReceiverType(e)
				switch {
				case graph.IsUnresolvedTarget(id):
					function, _ := goReceiverFunc(e)
					if receiver != "" || function != "" || e.Meta["recv_field"] != nil {
						o.reopen(e, name)
					}
				case e.Meta["dispatch"] == "interface",
					moved[name] && (e.Origin == graph.OriginASTInferred || !strings.HasSuffix(id, "::"+receiver+"."+name)):
					o.reopen(e, name)
				}
			}
		}
	}

	// Calls on the result of a changed function, through a changed field, or
	// on a type that was missing or is now.
	targets = targets[:0]
	lookup = slices.Collect(maps.Keys(results))
	for name := range existing {
		lookup = append(lookup, name, "New"+name)
	}
	made := o.named(lookup, repo)
	for key := range resultIn {
		dir, name, _ := strings.Cut(key, "\x00")
		importPath := strings.TrimPrefix(strings.TrimPrefix(dir, repo), "/")
		if importPath = strings.TrimSuffix(o.r.goModules[repo]+"/"+importPath, "/"); importPath == o.r.goModules[repo]+"/." {
			importPath = o.r.goModules[repo]
		}
		targets = append(targets, graph.UnresolvedNameCandidateIDsForName(name, repo)...)
		targets = append(targets, graph.UnresolvedNameCandidateIDsForName("extern::"+importPath+"::"+name, repo)...)
		for _, n := range made[name] {
			if n.Kind == graph.KindFunction && filePathDir(n.FilePath) == dir {
				targets = append(targets, n.ID)
			}
		}
	}
	for name := range existing {
		for _, use := range []string{name, "New" + name} {
			targets = append(targets, graph.UnresolvedNameCandidateIDsForName(use, repo)...)
			for _, n := range made[use] {
				targets = append(targets, n.ID)
			}
		}
	}
	callers := o.members(targets, graph.EdgeCalls, graph.EdgeReferences, graph.EdgeTypedAs, graph.EdgeInstantiates)
	if len(fields) > 0 {
		callers = append(callers, methods...)
	}
	if len(callers) == 0 {
		return
	}
	slices.Sort(callers)
	for _, edges := range o.r.graph.GetOutEdgesByNodeIDs(slices.Compact(callers)) {
		for _, e := range edges {
			function, _ := goReceiverFunc(e)
			field, _ := e.Meta["recv_field"].(string)
			if results[function] || results["New"+edgeReceiverType(e)] || existing[edgeReceiverType(e)] || fields[field] {
				o.reopen(e, goMemberName(e.To))
			}
		}
	}
}

// named returns the Go nodes called one of names, by name.
func (o *goReopen) named(names []string, repo string) map[string][]*graph.Node {
	if len(names) == 0 {
		return nil
	}
	slices.Sort(names)
	return graph.FindNodesByNamesInRepoLanguages(o.r.graph, slices.Compact(names), repo, []string{"go"})
}

// typesNamed is named without what is not a type.
func (o *goReopen) typesNamed(names []string, repo string) map[string][]*graph.Node {
	types := map[string][]*graph.Node{}
	for name, nodes := range o.named(names, repo) {
		for _, n := range nodes {
			if n.Kind == graph.KindType || n.Kind == graph.KindInterface {
				types[name] = append(types[name], n)
			}
		}
	}
	return types
}

// methods returns the methods declared on types. They are read from the nodes
// of the types' packages: a method in another file than its type has lost its
// link to it when that file has just been saved.
func (o *goReopen) methods(types []string, repo string) (ids []string) {
	if len(types) > 0 && o.files == nil {
		o.files, o.declared = map[string][]string{}, map[string]map[string][]string{}
		var repos []string // all
		if repo != "" {
			repos = []string{repo}
		}
		for file := range graph.FileNodeIdentitiesSeq(o.r.graph, repos) {
			if strings.HasSuffix(file.FilePath, ".go") {
				dir := filePathDir(file.FilePath)
				o.files[dir] = append(o.files[dir], file.FilePath)
			}
		}
	}
	var files []string
	for _, id := range types {
		dir := filePathDir(id[:strings.LastIndex(id, "::")])
		if o.declared[dir] == nil {
			o.declared[dir] = map[string][]string{}
			files = append(files, o.files[dir]...)
		}
	}
	if len(files) > 0 {
		var nodes []*graph.Node
		if finder, ok := o.r.graph.(graph.NodesInFilesByKindFinder); ok {
			nodes = finder.NodesInFilesByKind(files, []graph.NodeKind{graph.KindMethod})
		} else {
			for _, in := range o.r.graph.GetFileNodesByPaths(files) {
				nodes = append(nodes, in...)
			}
		}
		for _, n := range nodes {
			if byType := o.declared[filePathDir(n.FilePath)]; n.Kind == graph.KindMethod && byType != nil {
				receiver := stripGoTypeArgs(nodeReceiverType(n))
				byType[receiver] = append(byType[receiver], n.ID)
			}
		}
	}
	for _, id := range types {
		i := strings.LastIndex(id, "::")
		ids = append(ids, o.declared[filePathDir(id[:i])][id[i+2:]]...)
	}
	return ids
}

// members returns the sources of the edges of kinds into ids.
func (o *goReopen) members(ids []string, kinds ...graph.EdgeKind) (sources []string) {
	if len(ids) == 0 {
		return nil
	}
	for _, edges := range o.r.graph.GetInEdgesByNodeIDs(ids) {
		for _, e := range edges {
			if slices.Contains(kinds, e.Kind) {
				sources = append(sources, e.From)
			}
		}
	}
	return sources
}

// goMemberName returns the last name in a method's or field's ID, or in an
// unresolved reference.
func goMemberName(id string) string {
	name := id[strings.LastIndex(id, "::")+2:]
	return name[strings.LastIndexByte(name, '.')+1:]
}

// reopen has e, a call or value of method name, decided again. An edge the
// resolver did not bind itself stays.
func (o *goReopen) reopen(e *graph.Edge, name string) {
	id := graph.EdgeIdentityFor(e)
	if o.seen[id] || !strings.HasSuffix(e.FilePath, ".go") {
		return
	}
	switch e.Kind {
	case graph.EdgeCalls, graph.EdgeReads, graph.EdgeReferences:
	default:
		return
	}
	parked := graph.UnresolvedMarker + "*." + name
	switch {
	case e.To == graph.UnresolvedMarker+name: // by the deletion of its target
		o.batch = append(o.batch, graph.EdgeReindex{Edge: e, OldTo: e.To, OldKind: e.Kind})
		e.To = parked
	case !graph.IsUnresolvedTarget(e.To):
		if e.Origin != graph.OriginASTResolved && e.Origin != graph.OriginASTInferred ||
			e.Meta["semantic_source"] != nil || e.Meta["via"] != nil || e.Meta[MetaSynthesizedBy] != nil {
			return
		}
		move := graph.EdgeReindex{Edge: e, OldTo: e.To, OldKind: e.Kind}
		e.Origin, e.Tier, e.Confidence = "", "", 0
		e.To = parked
		if e.Kind == graph.EdgeReferences {
			e.Kind = graph.EdgeReads // as read, before it bound to a method
		}
		o.batch = append(o.batch, move)
	}
	o.seen[id] = true
	o.r.goReopened[o.r.edgeShape(e)] = struct{}{}
	if !o.inFiles[e.FilePath] {
		o.edges = append(o.edges, e)
	}
}
