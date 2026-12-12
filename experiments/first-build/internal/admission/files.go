package admission

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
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
			b, err := f.Content()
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
			total += len(b)
			sums[f.Path] = sumOf(f, b)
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
			var ofs []view.File
			json.Unmarshal(kinds.RecordsByName(fID.Type, ov).JSON, &ofs)
			for _, f := range ofs {
				b, _ := f.Content()
				old[f.Path] = sumOf(f, b)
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
func frameLines(v store.View, set []*pending) (map[string][]string, []string, error) {
	if len(set) == 0 {
		return nil, nil, nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return nil, nil, err
	}
	type onNode struct {
		sent  map[ident.ID]int
		names map[ident.ID]string
	}
	nodes := map[string]*onNode{}
	read := func(node string) (*onNode, error) {
		if n, ok := nodes[node]; ok {
			return n, nil
		}
		sent, names, err := view.NodeFilesSent(v, k, node)
		if err != nil {
			return nil, err
		}
		n := &onNode{sent, names}
		nodes[node] = n
		return n, nil
	}
	// Where each workload of the changeset runs now, and what its files add as sent.
	mine, where := map[ident.ID]int{}, map[ident.ID]string{}
	for _, pd := range set {
		mine[pd.row.ID] = view.FilesSent(view.FFiles(pd.kr, pd.object()))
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
	// with is the node's files as sent once the changeset's workloads on it, and add (unless
	// zero) as a newcomer, carry their new files; and the names of those whose files would be
	// withheld, as the session withholds them: the newcomers first, the most bytes first.
	with := func(node string, add ident.ID) (int, []string, error) {
		n, err := read(node)
		if err != nil {
			return 0, nil, err
		}
		sent, names := maps.Clone(n.sent), maps.Clone(n.names)
		newcomer := map[ident.ID]bool{}
		for _, pd := range set {
			if where[pd.row.ID] == node || pd.row.ID == add {
				sent[pd.row.ID], names[pd.row.ID], newcomer[pd.row.ID] = mine[pd.row.ID], pd.row.Name, true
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
	lines := map[string][]string{}
	var warns []string
	warned := map[string]bool{}
	for _, pd := range set {
		name, id := pd.row.Name, pd.row.ID
		if node, ok := where[id]; ok {
			total, out, err := with(node, ident.ID{})
			if err != nil {
				return nil, nil, err
			}
			lines[name] = append(lines[name], fmt.Sprintf("frame: its files add %d bytes to node %s's assignment set, as base64; the declared files of every workload on the node would add %d of the %d bytes one set carries (files alone counted)",
				mine[id], node, total, nodeproto.AssignBudget))
			if len(out) > 0 && !warned[node] {
				warned[node] = true
				warns = append(warns, fmt.Sprintf("warning[R0115]: node %s's assignment set would carry %d bytes of declared files with this changeset, past the %d one frame carries: the files of %s would not be sent, so an instance of theirs that runs keeps running and a new one, this changeset's among them, does not start; place a workload on another node, or put its files in its image or on a volume",
					node, total, nodeproto.AssignBudget, strings.Join(out, ", ")))
			}
			continue
		}
		ns, err := view.NodeSessions(v, k)
		if err != nil {
			return nil, nil, err
		}
		var over, fits []string
		for _, s := range ns {
			if s.Removed {
				continue
			}
			_, out, err := with(s.Object.Name, id)
			if err != nil {
				return nil, nil, err
			}
			if slices.Contains(out, name) {
				over = append(over, s.Object.Name)
			} else {
				fits = append(fits, s.Object.Name)
			}
		}
		l := fmt.Sprintf("frame: its files add %d bytes to its node's assignment set, as base64, of the %d bytes one set carries; its node is chosen after plan", mine[id], nodeproto.AssignBudget)
		if len(over) > 0 {
			l += fmt.Sprintf(", and on node %s they would not fit beside the files there (files alone counted)", strings.Join(over, ", "))
		}
		lines[name] = append(lines[name], l)
		if len(over) > 0 && len(fits) == 0 {
			warns = append(warns, fmt.Sprintf("warning[R0115]: workload %s's declared files fit beside the declared files of no node now (%s): wherever it is placed they would not be sent, and its instance would not start; put the files in its image or on a volume, or move another workload's files",
				name, strings.Join(over, ", ")))
		}
	}
	return lines, warns, nil
}

// filesDisplay is what plan shows as the files field's value in place of its content: the
// count and the bytes. The lines under the workload list each file.
func filesDisplay(f kinds.Field, v kinds.Value) json.RawMessage {
	var fs []view.File
	if v.JSON != nil {
		json.Unmarshal(kinds.RecordsByName(f.Type, v).JSON, &fs)
	}
	total := 0
	for _, x := range fs {
		b, _ := x.Content()
		total += len(b)
	}
	b, _ := json.Marshal(fmt.Sprintf("%d files, %d bytes (listed above)", len(fs), total))
	return b
}
