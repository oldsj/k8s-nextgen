package admission

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Declared files (plans/home-cluster.md, 1.2). A workload's files field lists files the node
// writes for each of its instances and binds read-only at their paths. Plan checks them by the
// rules the node applies again (nodeproto/filerule.go): a refusal names the file's field and
// writes nothing. Plan never prints a file's content: it prints each file's path, size and
// SHA-256, the old and new of a changed file, and the total against the cap.

// fileSum is what plan prints of one file.
type fileSum struct {
	bytes int
	sum   string
	mode  string
	user  string
}

func sumOf(f view.File, b []byte) fileSum {
	s := sha256.Sum256(b)
	mode := f.Mode
	if mode == "" {
		mode = "0444"
	}
	user := "the process's"
	if f.User != nil {
		user = fmt.Sprint(*f.User)
	}
	return fileSum{bytes: len(b), sum: hex.EncodeToString(s[:]), mode: mode, user: user}
}

// fileSumOf is what plan prints of one file in either form: a stored file's size and digest
// are its reference's (the content's name encodes the digest), so its content is not read.
func fileSumOf(f view.File) fileSum {
	if !f.IsStored() {
		b, _ := f.Content()
		return sumOf(f, b)
	}
	s := sumOf(f, nil)
	s.bytes, s.sum = f.Bytes(), view.ContentSum(*f.Stored)
	return s
}

// filesOf is a files value, stored form, by sub-field name.
func filesOf(f kinds.Field, v kinds.Value) []view.File {
	var fs []view.File
	if v.JSON != nil {
		json.Unmarshal(kinds.RecordsByName(f.Type, v).JSON, &fs)
	}
	return fs
}

// checkFiles checks each workload's declared files, and returns what plan prints under each
// workload whose files the changeset sets, keyed by the workload's name, and those workloads.
func checkFiles(objs []*pending, add func(kinds.Rejection)) (map[string][]string, []*pending) {
	lines := map[string][]string{}
	var set []*pending
	for _, pd := range objs {
		if pd.row.Op == entry.Retire || pd.newKR != nil || pd.kr.Name != "workload" {
			continue
		}
		fID, ok := pd.kr.FieldByName(kinds.WorkloadFiles.Name)
		if !ok {
			continue
		}
		name := pd.row.Name
		refuse := func(field, format string, a ...any) {
			add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: field, Message: fmt.Sprintf(format, a...)})
		}
		o := pd.object()
		fs := view.FFiles(pd.kr, o)
		if len(fs) == 0 && pd.row.Op == entry.Insert {
			continue
		}
		var mounts, secrets []string
		for _, m := range view.FMounts(pd.kr, o) {
			mounts = append(mounts, m.Path)
		}
		refs, _ := view.FSecretRefs(pd.kr, o)
		for _, r := range refs {
			if r.Deliver != "environment" && r.Path != "" {
				secrets = append(secrets, r.Path)
			}
		}
		if len(fs) > nodeproto.MaxFiles {
			refuse("files", "%d files; a workload declares at most %d", len(fs), nodeproto.MaxFiles)
			continue
		}
		good, total := true, 0
		sums := map[string]fileSum{}
		for i, f := range fs {
			at := fmt.Sprintf("files[%d]", i)
			if err := nodeproto.CheckFilePath(f.Path); err != nil {
				refuse(at+".path", "%v", err)
				good = false
				continue
			}
			// A stored file (release 11) was checked when it was stored: an update of another
			// field carries it as it is, and its size counts against the cap.
			var b []byte
			var err error
			if !f.IsStored() {
				b, err = f.Content()
			}
			if err != nil {
				field := at + ".text"
				if f.Base64 != nil && f.Text == nil {
					field = at + ".base64"
				}
				refuse(field, "file %s: %v", f.Path, err)
				good = false
			}
			mode := f.Mode
			if mode == "" {
				mode = "0444"
			}
			if _, err := nodeproto.ParseFileMode(mode); err != nil {
				refuse(at+".mode", "file %s: %v", f.Path, err)
				good = false
			}
			// The kind's type admits a uid up to 4294967294, as a secret's does; the node
			// takes 0 to 2147483647 (nodeproto.CheckFiles), so plan refuses the rest here.
			if f.User != nil && (*f.User < 0 || *f.User > nodeproto.MaxSecretUser) {
				refuse(at+".user", "file %s: user %d is not a user id the node takes (0 to %d); leave user out for the process's own", f.Path, *f.User, nodeproto.MaxSecretUser)
				good = false
			}
			for j, g := range fs[:i] {
				if c := nodeproto.FileConflict(f.Path, g.Path, fmt.Sprintf("files[%d]", j)); c != "" {
					refuse(at+".path", "%s", c)
					good = false
				}
			}
			for _, m := range mounts {
				if c := nodeproto.FileConflict(f.Path, m, "a volume's mount"); c != "" {
					refuse(at+".path", "%s", c)
					good = false
				}
			}
			for _, s := range secrets {
				if c := nodeproto.FileConflict(f.Path, s, "a secret"); c != "" {
					refuse(at+".path", "%s", c)
					good = false
				}
			}
			s := sumOf(f, b)
			if f.IsStored() {
				s = fileSumOf(f)
			}
			sums[f.Path] = s
			total += s.bytes
		}
		if total > nodeproto.MaxFilesBytes {
			refuse("files", "the files hold %d bytes in all once decoded; a workload's files hold at most %d (%d KiB): a larger file belongs in the image or on a volume",
				total, nodeproto.MaxFilesBytes, nodeproto.MaxFilesBytes>>10)
			good = false
		}
		if !good {
			continue
		}
		if _, ok := pd.row.Set[fID.ID]; !ok {
			continue // the files did not change: plan has nothing to say of them
		}
		if len(fs) > 0 {
			set = append(set, pd)
		}
		// The files before this changeset, for an update that changes them.
		old := map[string]fileSum{}
		if ov, ok := pd.row.Old[fID.ID]; ok && ov.JSON != nil {
			for _, f := range filesOf(fID, ov) {
				old[f.Path] = fileSumOf(f)
			}
		}
		ls := []string{fmt.Sprintf("files: %d, %d bytes in all of a cap of %d (%d KiB); each is a read-only file in every instance",
			len(fs), total, nodeproto.MaxFilesBytes, nodeproto.MaxFilesBytes>>10)}
		for _, f := range fs {
			n := sums[f.Path]
			was, had := old[f.Path]
			switch {
			case pd.row.Op == entry.Insert || len(old) == 0 && !had:
				ls = append(ls, fmt.Sprintf("file %s: %d bytes, sha256 %s, mode %s, owner %s", f.Path, n.bytes, n.sum, n.mode, n.user))
			case !had:
				ls = append(ls, fmt.Sprintf("file %s: added, %d bytes, sha256 %s, mode %s, owner %s", f.Path, n.bytes, n.sum, n.mode, n.user))
			case was == n:
				ls = append(ls, fmt.Sprintf("file %s: unchanged, %d bytes, sha256 %s", f.Path, n.bytes, n.sum))
			default:
				l := fmt.Sprintf("file %s: changed, %d -> %d bytes, sha256 %s -> %s", f.Path, was.bytes, n.bytes, was.sum, n.sum)
				if was.mode != n.mode {
					l += fmt.Sprintf(", mode %s -> %s", was.mode, n.mode)
				}
				if was.user != n.user {
					l += fmt.Sprintf(", owner %s -> %s", was.user, n.user)
				}
				ls = append(ls, l)
			}
			delete(old, f.Path)
		}
		var gone []string
		for p := range old {
			gone = append(gone, p)
		}
		sort.Strings(gone)
		for _, p := range gone {
			ls = append(ls, fmt.Sprintf("file %s: removed, was %d bytes, sha256 %s", p, old[p].bytes, old[p].sum))
		}
		lines[name] = ls
	}
	return lines, set
}

// frameLines says what plan can know of one frame on a node (nodeproto.AssignBudget, R0115)
// for each workload in set, whose files the changeset sets: a line under the workload, and a
// warning when its files, or another's, would be withheld. The control plane chooses a node
// after plan, so plan knows the node only of a workload that runs now: its next generation
// is taken to start on the node it runs on. It counts the declared files alone, as the set
// carries them; the set's other content (certificates, secret values) is not counted, so a
// node near the frame can withhold more than plan says. It reads the placements of the nodes
// it names, and of every node for a workload that runs nowhere now.
//
// A node at protocol 15 is sent a stored file by its digest and size, and one stored inline
// since release 10 as base64; a node below 15 is sent every file as base64 (internal/session,
// files.go). Which protocol a node speaks is known to its session alone, not to the store, so
// plan cannot tell. The warning counts the set as a node at 15 is sent it, which no node is
// sent less of, so it holds whatever the node speaks. Where the set as a node below 15 is sent
// it would pass the frame and the set at 15 would not, plan says so in one more line under the
// workload, not as a warning: such a node may open R0115.
func frameLines(v store.View, set []*pending) (map[string][]string, []string, error) {
	if len(set) == 0 {
		return nil, nil, nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return nil, nil, err
	}
	// sent is what each workload on the node adds to its set at 15 and below 15 (inline).
	type onNode struct {
		sent, inline map[ident.ID]int
		names        map[ident.ID]string
	}
	nodes := map[string]*onNode{}
	read := func(node string) (*onNode, error) {
		if n, ok := nodes[node]; ok {
			return n, nil
		}
		files, names, err := nodeFiles(v, k, node)
		if err != nil {
			return nil, err
		}
		n := &onNode{map[ident.ID]int{}, map[ident.ID]int{}, names}
		for id, fs := range files {
			n.sent[id], n.inline[id] = filesSentAt15(fs), view.FilesSent(fs)
		}
		nodes[node] = n
		return n, nil
	}
	// The changeset's files are as declared here: the turn stores each one after plan's checks
	// (storeFiles), on a store that has the kind file_content (release 11).
	_, err = v.Kind(k.Root, "file_content")
	if err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, nil, err
	}
	stores := err == nil
	// Where each workload of the changeset runs now, and what its files add as sent.
	mine, mineInline, where := map[ident.ID]int{}, map[ident.ID]int{}, map[ident.ID]string{}
	for _, pd := range set {
		fs := view.FFiles(pd.kr, pd.object())
		mineInline[pd.row.ID] = view.FilesSent(fs)
		if stores {
			fs = asStored(fs)
		}
		mine[pd.row.ID] = filesSentAt15(fs)
		if pd.row.Op != entry.Update {
			continue
		}
		inst, has, err := view.InstanceOf(v, k, pd.row.ID)
		if err != nil {
			return nil, nil, err
		}
		if has && view.Str(k.Instance, inst, "node") != "" {
			where[pd.row.ID] = view.Str(k.Instance, inst, "node")
		}
	}
	// with is the node's files as sent, at 15 or (inline) below it, once the changeset's
	// workloads on it, and add (unless zero) as a newcomer, carry their new files; and the
	// names of those whose files would be withheld, as the session withholds them: the
	// newcomers first, the most bytes first.
	with := func(node string, add ident.ID, inline bool) (int, []string, error) {
		n, err := read(node)
		if err != nil {
			return 0, nil, err
		}
		sent, own := n.sent, mine
		if inline {
			sent, own = n.inline, mineInline
		}
		sent, names := maps.Clone(sent), maps.Clone(n.names)
		newcomer := map[ident.ID]bool{}
		for _, pd := range set {
			if where[pd.row.ID] == node || pd.row.ID == add {
				sent[pd.row.ID], names[pd.row.ID], newcomer[pd.row.ID] = own[pd.row.ID], pd.row.Name, true
			}
		}
		total := 0
		var ids []ident.ID
		for id, b := range sent {
			total += b
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool {
			a, b := ids[i], ids[j]
			if newcomer[a] != newcomer[b] {
				return newcomer[a]
			}
			if sent[a] != sent[b] {
				return sent[a] > sent[b]
			}
			return names[a] < names[b]
		})
		var out []string
		for left := total; left > nodeproto.AssignBudget && len(ids) > 0; ids = ids[1:] {
			left -= sent[ids[0]]
			out = append(out, names[ids[0]])
		}
		return total, out, nil
	}
	const below15 = "frame: a node below protocol 15 is sent each stored file inline, as base64"
	const cannotTell = "plan cannot tell which protocol a node speaks"
	lines := map[string][]string{}
	var warns []string
	warned := map[string]bool{}
	for _, pd := range set {
		name, id := pd.row.Name, pd.row.ID
		if node, ok := where[id]; ok {
			total, out, err := with(node, ident.ID{}, false)
			if err != nil {
				return nil, nil, err
			}
			lines[name] = append(lines[name], fmt.Sprintf("frame: its files add %d bytes to node %s's assignment set as a node at protocol 15 is sent them; the declared files of every workload on the node would add %d of the %d bytes one set carries (files alone counted)",
				mine[id], node, total, nodeproto.AssignBudget))
			if len(out) > 0 {
				if !warned[node] {
					warned[node] = true
					warns = append(warns, fmt.Sprintf("warning[R0115]: node %s's assignment set would carry %d bytes of declared files with this changeset, past the %d one frame carries: the files of %s would not be sent, so an instance of theirs that runs keeps running and a new one, this changeset's among them, does not start; place a workload on another node, or put its files in its image or on a volume",
						node, total, nodeproto.AssignBudget, strings.Join(out, ", ")))
				}
				continue
			}
			totalIn, outIn, err := with(node, ident.ID{}, true)
			if err != nil {
				return nil, nil, err
			}
			if len(outIn) > 0 {
				lines[name] = append(lines[name], fmt.Sprintf("%s: there its files add %d bytes, node %s's set would carry %d bytes of declared files, past the %d one frame carries, and R0115 may open on %s; %s",
					below15, mineInline[id], node, totalIn, nodeproto.AssignBudget, strings.Join(outIn, ", "), cannotTell))
			}
			continue
		}
		ns, err := view.NodeSessions(v, k)
		if err != nil {
			return nil, nil, err
		}
		var over, fits, overInline []string
		for _, s := range ns {
			if s.Removed {
				continue
			}
			_, out, err := with(s.Object.Name, id, false)
			if err != nil {
				return nil, nil, err
			}
			if slices.Contains(out, name) {
				over = append(over, s.Object.Name)
				continue
			}
			fits = append(fits, s.Object.Name)
			if _, out, err = with(s.Object.Name, id, true); err != nil {
				return nil, nil, err
			}
			if slices.Contains(out, name) {
				overInline = append(overInline, s.Object.Name)
			}
		}
		l := fmt.Sprintf("frame: its files add %d bytes to its node's assignment set as a node at protocol 15 is sent them, of the %d bytes one set carries; its node is chosen after plan", mine[id], nodeproto.AssignBudget)
		if len(over) > 0 {
			l += fmt.Sprintf(", and on node %s they would not fit beside the files there (files alone counted)", strings.Join(over, ", "))
		}
		lines[name] = append(lines[name], l)
		if len(over) > 0 && len(fits) == 0 {
			warns = append(warns, fmt.Sprintf("warning[R0115]: workload %s's declared files fit beside the declared files of no node now (%s): wherever it is placed they would not be sent, and its instance would not start; put the files in its image or on a volume, or move another workload's files",
				name, strings.Join(over, ", ")))
		}
		if len(overInline) > 0 {
			lines[name] = append(lines[name], fmt.Sprintf("%s: there its files add %d bytes, and on node %s they would not fit beside the files there, so R0115 may open on it; %s",
				below15, mineInline[id], strings.Join(overInline, ", "), cannotTell))
		}
	}
	return lines, warns, nil
}

// filesSentAt15 is what a list of files adds to a node's assignment set at protocol 15: a
// stored file travels as its digest and size with no content, and a file stored inline since
// release 10 as base64, as view.FilesSent counts every file.
func filesSentAt15(fs []view.File) int {
	n := view.FilesSent(fs)
	for _, f := range fs {
		if f.IsStored() {
			d, _ := json.Marshal(nodeproto.FileDigest{SHA256: view.ContentSum(*f.Stored), Size: int64(f.Bytes())})
			n += len(`,"digest":`) + len(d) - base64.StdEncoding.EncodedLen(f.Bytes())
		}
	}
	return n
}

// asStored is fs as the turn stores them: each file that holds its bytes refers to its
// content by name, with its size. A file whose content does not decode is left as it is
// (checkFiles refuses it).
func asStored(fs []view.File) []view.File {
	out := slices.Clone(fs)
	for i, f := range out {
		if f.IsStored() {
			continue
		}
		b, err := f.Content()
		if err != nil {
			continue
		}
		name, _ := view.ContentName(b)
		size := int64(len(b))
		out[i].Stored, out[i].Size = &name, &size
	}
	return out
}

// nodeFiles is, for each workload with an instance in the node's assignment set
// (view.Assignments), its placement's files and the workload's name: view.NodeFilesSent's
// walk, keeping the files so that frameLines counts them at 15 and below.
func nodeFiles(v store.View, k view.Kinds, node string) (map[ident.ID][]view.File, map[ident.ID]string, error) {
	insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(node))
	if err != nil {
		return nil, nil, err
	}
	files, names := map[ident.ID][]view.File{}, map[ident.ID]string{}
	for _, in := range insts {
		if in.State != store.Live || view.Str(k.Instance, in, "state") != "placed" {
			continue
		}
		w, err := v.ObjectByID(view.ID(k.Instance, in, "workload"))
		if err != nil || w.State != store.Live {
			continue
		}
		if h := view.FStr(k.Workload, w, kinds.WorkloadHold); h != "" && h != "none" {
			continue
		}
		p, err := v.ObjectByID(view.ID(k.Instance, in, "placement"))
		if err != nil {
			continue
		}
		if fs := view.Files(k.Placement, p); len(fs) > 0 {
			files[w.ID], names[w.ID] = fs, w.Name
		}
	}
	return files, names, nil
}

// filesDisplay is what plan shows as the files field's value in place of its content: the
// count and the bytes. The lines under the workload list each file. For a file_content
// (release 11) it shows the bytes of text and base64 and never the bytes themselves, and its
// other fields as they are.
func filesDisplay(f kinds.Field, v kinds.Value) json.RawMessage {
	if f.Name == "text" || f.Name == "base64" {
		if v.Str == nil || *v.Str == "" {
			return kinds.Display(f, v)
		}
		b, _ := json.Marshal(fmt.Sprintf("%d characters, not shown", len(*v.Str)))
		return b
	}
	if f.Name != kinds.WorkloadFiles.Name {
		return kinds.Display(f, v)
	}
	fs := filesOf(f, v)
	total := 0
	for _, x := range fs {
		total += x.Bytes()
	}
	b, _ := json.Marshal(fmt.Sprintf("%d files, %d bytes (listed above)", len(fs), total))
	return b
}

// Declared files stored once (plans/release-11.md, decisions 2 to 8; slice F1). A person still
// declares a file's text or base64. The turn stores each distinct content once in the
// changeset's tenant, as a file_content named by its SHA-256 (view.ContentName), and rewrites
// the file to its reference and size; the placement copies the reference. A content is never
// shared, found or counted across a tenant's line: it is looked for in the changeset's own
// tenant only, so another tenant's plan of the same bytes says new, is charged for them, and
// holds its own copy. A content no live workload of the tenant uses after the changeset is
// retired in the same entry; one that a deleted workload still holds waits for it and goes
// after it, by the retirement controller.

// lookupContent is the tenant's live content of that name. It reads the changeset's own
// tenant and no other (decision 2).
func lookupContent(v store.View, t store.Tenant, kr kinds.KindRev, name string) (store.Object, bool, error) {
	o, err := v.Object(t.ID, kr.Kind, name)
	if errors.Is(err, store.ErrNotFound) {
		return store.Object{}, false, nil
	}
	return o, err == nil, err
}

// FilesQuota is tenant t's files quota (decision 8): its files field, or the default. The root
// tenant, which has no object, has the default.
func FilesQuota(v store.View, t store.Tenant) (int64, error) {
	if t.Parent == t.ID {
		return DefaultTenantFiles, nil
	}
	o, err := v.ObjectByID(t.ID)
	if err != nil {
		return 0, err
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return 0, err
	}
	if !view.FHas(kr, o, kinds.TenantFiles) {
		return DefaultTenantFiles, nil
	}
	return view.FInt(kr, o, kinds.TenantFiles), nil
}

// FilesHeld is the bytes of tenant t's live contents, each once.
func FilesHeld(v store.View, t store.Tenant, kr kinds.KindRev) (int64, error) {
	var held int64
	for pos := (store.Position{}); ; {
		page, next, err := v.List(t.ID, kr.Kind, pos, 0)
		if err != nil {
			return 0, err
		}
		for _, o := range page {
			if o.State == store.Live {
				_, n := view.ContentFacts(kr, o)
				held += n
			}
		}
		if next.Done() {
			return held, nil
		}
		pos = next
	}
}

// storeFiles expands the changeset: each workload whose files it sets has every file stored
// once and rewritten to its reference; the contents the changeset leaves unused are retired;
// and the tenant's quota is checked (Q0203). It adds the file_content rows to objs, and
// removes a workload put whose files, once stored, are the ones it has and which changes
// nothing else. lines is what plan prints under each workload (checkFiles), and gains each
// file's stored line, the removed contents and the quota. It runs after every check that reads
// a declaration as the person wrote it (checkFiles, checkShapes11), and before references are
// resolved, so the entry's references, write budget and plan are the ordinary ones.
func storeFiles(v store.View, t, root store.Tenant, rr *refResolver, objs *[]*pending, ev *evaluation,
	lines map[string][]string, writer ident.ID, gen rev.Gen, add func(kinds.Rejection)) error {
	kr, err := v.Kind(root.ID, "file_content")
	if errors.Is(err, store.ErrNotFound) {
		return nil // a store before release 11 has no such kind
	}
	if err != nil {
		return err
	}
	type content struct {
		obj  store.Object // the tenant's live object, when held
		held bool
		pd   *pending // this changeset's insert of it
	}
	known := map[string]*content{}
	find := func(name string) (*content, error) {
		if c, ok := known[name]; ok {
			return c, nil
		}
		o, held, err := lookupContent(v, t, kr, name)
		if err != nil {
			return nil, err
		}
		c := &content{obj: o, held: held}
		known[name] = c
		return c, nil
	}
	// byID is the changeset's rows by identity. Collection reads a workload in it by its values
	// after the changeset (usedNow), and a stored referrer not in it as the live user it is.
	byID := map[ident.ID]*pending{}
	for _, pd := range *objs {
		byID[pd.row.ID] = pd
	}
	// left is each content a changed or deleted workload no longer uses, with that workload's
	// name and whether it is deleted, in the order found.
	type leaving struct {
		by      string
		deleted bool
	}
	left := map[string]leaving{}
	var order []string
	leave := func(name, by string, deleted bool) {
		if _, ok := left[name]; !ok {
			left[name] = leaving{by, deleted}
			order = append(order, name)
		}
	}
	var added int64
	firstNew, setAny := "", false
	var stored []string // workloads whose files this changeset sets, for the quota's line
	for _, pd := range slices.Clone(*objs) {
		if pd.newKR != nil || pd.kr.Name != "workload" || pd.kr.Tenant != root.ID {
			continue
		}
		f, ok := pd.kr.FieldByName(kinds.WorkloadFiles.Name)
		if !ok {
			continue
		}
		name := pd.row.Name
		if pd.row.Op == entry.Retire {
			for _, x := range filesOf(f, pd.vals[f.ID]) {
				if x.IsStored() {
					leave(*x.Stored, name, true)
				}
			}
			continue
		}
		nv, set := pd.row.Set[f.ID]
		if !set {
			// A workload carried from release 10 keeps its files inline until one changes
			// (decision 11), and plan says so whenever it touches the workload.
			for _, x := range filesOf(f, pd.vals[f.ID]) {
				if !x.IsStored() && pd.row.Op == entry.Update {
					lines[name] = append(lines[name], "files stored inline since release 10; stored once at their next change")
					break
				}
			}
			continue
		}
		fs := filesOf(f, nv)
		recs := make([]map[string]any, 0, len(fs))
		status := map[string]string{}
		uses := map[string]bool{}
		good := true
		for _, x := range fs {
			rec := map[string]any{"path": x.Path, "mode": x.Mode}
			if x.User != nil {
				rec["user"] = *x.User
			}
			if x.IsStored() { // a person's content: refused (P0409); carried as it is
				rec["content"], rec["size"] = *x.Stored, x.Size
				recs = append(recs, rec)
				continue
			}
			b, err := x.Content()
			if err != nil {
				good = false // refused by checkFiles
				break
			}
			cn, sum := view.ContentName(b)
			rec["content"], rec["size"] = cn, len(b)
			recs = append(recs, rec)
			uses[cn] = true
			c, err := find(cn)
			if err != nil {
				return err
			}
			switch {
			case c.pd != nil:
				status[x.Path] = "stored: new in this changeset, once"
			case c.held:
				status[x.Path] = "stored: already in this tenant"
			default:
				vals := map[kinds.FieldID]kinds.Value{}
				for _, fd := range kr.Fields {
					switch fd.Name {
					case "sha256":
						vals[fd.ID] = kinds.StrValue(sum)
					case "size":
						vals[fd.ID] = kinds.IntValue(int64(len(b)))
					case "text", "base64":
						vals[fd.ID] = kinds.StrValue("")
					default:
						vals[fd.ID] = kinds.AbsentValue()
					}
				}
				// The content keeps the form its first declaration gave it.
				which, as := "text", ""
				if x.Text != nil {
					as = *x.Text
				} else {
					which, as = "base64", *x.Base64
				}
				if fd, ok := kr.FieldByName(which); ok {
					vals[fd.ID] = kinds.StrValue(as)
				}
				id := ident.New()
				c.pd = &pending{kr: kr, vals: vals, row: entry.Row{Op: entry.Insert, KindRev: kr.ID, ID: id, Tenant: t.ID,
					Name: cn, Rev: rev.Revision{Gen: gen, N: 1}, Writer: writer, Set: vals}}
				*objs = append(*objs, c.pd)
				rr.creates[nameKey{kr.Kind, cn}] = id
				status[x.Path] = fmt.Sprintf("stored: new, %d bytes", len(b))
				added += int64(len(b))
				if firstNew == "" {
					firstNew = name
				}
			}
		}
		if !good {
			continue
		}
		raw, _ := json.Marshal(recs)
		vals, rej := kinds.ValidateSome(pd.kr, map[string]json.RawMessage{f.Name: raw})
		if len(rej) > 0 {
			return fmt.Errorf("workload %s: its stored files do not validate: %s", name, rej[0].Message)
		}
		nv = vals[f.ID]
		pd.vals[f.ID] = nv
		delete(rr.done, pd) // resolved again with the references
		if pd.row.Op == entry.Update {
			old := pd.row.Old[f.ID]
			for _, x := range filesOf(f, old) {
				if x.IsStored() && !uses[*x.Stored] {
					leave(*x.Stored, name, false)
				}
			}
			// Declared again as they are stored: the files do not change.
			if kinds.Equal(old, nv) {
				delete(pd.row.Set, f.ID)
				delete(pd.row.Old, f.ID)
				delete(lines, name)
				if len(pd.row.Set) == 0 {
					*objs = slices.DeleteFunc(*objs, func(x *pending) bool { return x == pd })
					delete(byID, pd.row.ID) // not in the changeset: collection counts it as a live user
					ev.plan.Objects = append(ev.plan.Objects, ObjectDiff{Op: "unchanged", Kind: pd.kr.Name, Name: name, ID: pd.row.ID, Fields: []FieldDiff{}})
				}
				continue
			}
		}
		pd.row.Set[f.ID] = nv
		setAny = true
		stored = append(stored, name)
		for i, l := range lines[name] {
			for _, x := range fs {
				if s := status[x.Path]; s != "" && strings.HasPrefix(l, "file "+x.Path+": ") && !strings.HasPrefix(l, "file "+x.Path+": removed") {
					lines[name][i] = l + "; " + s
				}
			}
		}
	}

	// What is used after the changeset: by its own workloads, and by the tenant's others.
	usedNow := map[string]bool{}
	for _, pd := range *objs {
		if pd.newKR != nil || pd.kr.Name != "workload" || pd.row.Op == entry.Retire {
			continue
		}
		if f, ok := pd.kr.FieldByName(kinds.WorkloadFiles.Name); ok {
			for _, x := range filesOf(f, pd.vals[f.ID]) {
				if x.IsStored() {
					usedNow[*x.Stored] = true
				}
			}
		}
	}
	var removed int64
	for _, cn := range order {
		if usedNow[cn] {
			continue
		}
		c, err := find(cn)
		if err != nil {
			return err
		}
		if !c.held || rr.deletes[c.obj.ID] != nil {
			continue
		}
		refs, err := v.Referrers(c.obj.ID)
		if err != nil {
			return err
		}
		used := false
		for _, r := range refs {
			if byID[r.From.ID] == nil && r.From.State == store.Live {
				used = true
				break
			}
		}
		if used {
			continue
		}
		// Its retire also empties the live row's bytes, so neither its retiring nor its
		// tombstone revision copies them into history again; the bytes stay in its first
		// revision there and in the log (decision 1's cost).
		o := c.obj
		row := entry.Row{Op: entry.Retire, KindRev: o.KindRev, ID: o.ID, Tenant: t.ID, Name: o.Name, Rev: o.Rev.Next(gen), Prev: o.Rev, Writer: writer}
		for _, n := range []string{"text", "base64"} {
			if fd, ok := kr.FieldByName(n); ok {
				if x := o.Fields[fd.ID]; x.Str != nil && *x.Str != "" {
					if row.Set == nil {
						row.Set = map[kinds.FieldID]kinds.Value{}
					}
					row.Set[fd.ID] = kinds.StrValue("")
				}
			}
		}
		pd := &pending{kr: kr, vals: o.Fields, row: row}
		*objs = append(*objs, pd)
		rr.deletes[o.ID] = pd
		sum, size := view.ContentFacts(kr, o)
		removed += size
		l := fmt.Sprintf("content sha256 %s, %d bytes: no longer used, removed", sum, size)
		if left[cn].deleted {
			l = fmt.Sprintf("content sha256 %s, %d bytes: used by no workload once this one is gone, removed after it", sum, size)
		}
		lines[left[cn].by] = append(lines[left[cn].by], l)
	}

	if !setAny && removed == 0 {
		return nil
	}
	quota, err := FilesQuota(v, t)
	if err != nil {
		return err
	}
	held, err := FilesHeld(v, t, kr)
	if err != nil {
		return err
	}
	after := held + added - removed
	for _, name := range stored {
		lines[name] = append(lines[name], fmt.Sprintf("files quota: tenant %s holds %d bytes of file content after this changeset, of its quota of %d (%s)",
			t.Path, after, quota, quantity(quota)))
	}
	if added > 0 && after > quota {
		add(kinds.Rejection{Code: CodeFilesQuota, Object: firstNew, Field: "files",
			Message: fmt.Sprintf("tenant %s would hold %d bytes of file content after this changeset, past its files quota of %d (%s): it holds %d now, and this changeset stores %d new and removes %d",
				t.Path, after, quota, quantity(quota), held, added, removed),
			Help: fmt.Sprintf("raise files on tenant %s, in the tenant above it, or remove files its workloads no longer use", t.Path)})
	}
	return nil
}

// quantity is a byte count in the largest binary unit that divides it, as a quota is written.
func quantity(n int64) string {
	for _, u := range []struct {
		s string
		n int64
	}{{"Gi", 1 << 30}, {"Mi", 1 << 20}, {"Ki", 1 << 10}} {
		if n >= u.n && n%u.n == 0 {
			return fmt.Sprintf("%d%s", n/u.n, u.s)
		}
	}
	return fmt.Sprint(n)
}
