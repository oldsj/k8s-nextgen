package view

import (
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// A backup set (plans/release-13.md, decision 1): the volumes of one tenant whose workloads are
// joined by declared calls, in either direction, through any number of workloads. Two volumes
// that one workload mounts are in one set. A volume that no workload mounts is alone, and a
// volume whose backup is off is in no set. The set is not stored: it is found from the store
// each time, by joinSets, in four places: controller:backups (who leads a run and when it is
// owed), the orders a node is sent (BackupOrders), plan's lines (admission/backups.go) and
// `view volume` (api/backups.go).

// SetWorkload is one workload as a set is found from it: its name, the workloads it calls and
// the volumes it mounts, by name in its tenant.
type SetWorkload struct {
	Name   string
	Calls  []string
	Mounts []string
}

// SetsOf joins workloads by their calls and their mounts, and gives, for each volume a workload
// mounts, the names of the volumes in its set, sorted, itself among them. A call to a workload
// that is not among ws joins nothing. A volume no workload mounts is not in the map.
func SetsOf(ws []SetWorkload) map[string][]string {
	find, keys := joinSets(ws)
	byRoot := map[string][]string{}
	for _, x := range keys {
		if name, ok := strings.CutPrefix(x, "v:"); ok {
			byRoot[find(x)] = append(byRoot[find(x)], name)
		}
	}
	out := map[string][]string{}
	for _, names := range byRoot {
		slices.Sort(names)
		for _, n := range names {
			out[n] = names
		}
	}
	return out
}

// SetGroup is one part of the workloads joined by calls and mounts: its volumes and its
// workloads, by name, sorted.
type SetGroup struct {
	Volumes   []string
	Workloads []string
}

// SetGroups joins ws as SetsOf does and gives each part that mounts a volume, in the order of
// its first volume's name.
func SetGroups(ws []SetWorkload) []SetGroup {
	find, keys := joinSets(ws)
	by := map[string]*SetGroup{}
	var roots []string
	for _, x := range keys {
		r := find(x)
		g := by[r]
		if g == nil {
			g = &SetGroup{}
			by[r] = g
			roots = append(roots, r)
		}
		if n, ok := strings.CutPrefix(x, "v:"); ok {
			g.Volumes = append(g.Volumes, n)
		} else if n, ok := strings.CutPrefix(x, "w:"); ok {
			g.Workloads = append(g.Workloads, n)
		}
	}
	var out []SetGroup
	for _, r := range roots {
		if g := by[r]; len(g.Volumes) > 0 {
			out = append(out, *g)
		}
	}
	slices.SortFunc(out, func(a, b SetGroup) int { return strings.Compare(a.Volumes[0], b.Volumes[0]) })
	return out
}

// joinSets joins "w:NAME" to each "v:VOLUME" it mounts and to each "w:NAME" it calls. find
// gives the key of a part's root, and keys lists every key seen, sorted.
func joinSets(ws []SetWorkload) (find func(string) string, keys []string) {
	parent := map[string]string{}
	find = func(x string) string {
		for {
			p, ok := parent[x]
			if !ok {
				parent[x] = x
				return x
			}
			if p == x {
				return x
			}
			parent[x] = parent[p]
			x = p
		}
	}
	union := func(a, b string) {
		if ra, rb := find(a), find(b); ra != rb {
			parent[ra] = rb
		}
	}
	known := map[string]bool{}
	for _, w := range ws {
		known[w.Name] = true
		find("w:" + w.Name)
	}
	for _, w := range ws {
		for _, m := range w.Mounts {
			union("w:"+w.Name, "v:"+m)
		}
		for _, c := range w.Calls {
			if known[c] {
				union("w:"+w.Name, "w:"+c)
			}
		}
	}
	for x := range parent {
		keys = append(keys, x)
	}
	slices.Sort(keys)
	return find, keys
}

// SetMember is one volume of a backup set, as the store holds it, with the workloads that
// mount it (live and retiring), each with whether it is held.
type SetMember struct {
	Volume   store.Object
	Kind     kinds.KindRev
	Mounters []SetMounter
}

// SetMounter is one workload that mounts a member.
type SetMounter struct {
	Object store.Object
	Held   bool
}

// AllHeld says whether every workload that mounts the member is held, with at least one.
func (m SetMember) AllHeld() bool {
	for _, w := range m.Mounters {
		if !w.Held {
			return false
		}
	}
	return len(m.Mounters) > 0
}

// BackupSet is a volume's backup set: its members by identity, and every workload the set
// joins, for a decision made on condition that none of them changed since the read.
type BackupSet struct {
	Members   []SetMember
	Workloads []store.Object
}

// Joined says whether the set has more than one member: a set to back up together. A set of
// one is a volume backed up alone.
func (s BackupSet) Joined() bool { return len(s.Members) > 1 }

// Names are the members' names, by identity.
func (s BackupSet) Names() []string {
	out := make([]string, 0, len(s.Members))
	for _, m := range s.Members {
		out = append(out, m.Volume.Name)
	}
	return out
}

// Has says whether id is a member.
func (s BackupSet) Has(id ident.ID) bool {
	return slices.ContainsFunc(s.Members, func(m SetMember) bool { return m.Volume.ID == id })
}

// FindBackupSet finds the backup set of the volume vol: from every workload of its tenant that
// is not retired, its calls, mounts and hold, and every volume they mount that is live and
// whose backup is not off. A volume mounted by no workload is a set of itself alone, and one
// that is off or not live is in none. It reads a workload's calls, mounts and hold and a
// volume's backup, and no other field, so a controller that declares those reads by the path
// all may call it.
func FindBackupSet(v store.View, k Kinds, vol store.Object) (BackupSet, error) {
	ws, err := store.ListAll(v, vol.Tenant, k.Workload.Kind)
	if err != nil {
		return BackupSet{}, err
	}
	krs := map[ident.ID]kinds.KindRev{}
	kindRev := func(o store.Object) (kinds.KindRev, error) {
		if kr, ok := krs[o.KindRev]; ok {
			return kr, nil
		}
		kr, err := v.KindRev(o.KindRev)
		if err == nil {
			krs[o.KindRev] = kr
		}
		return kr, err
	}
	var sw []SetWorkload
	byName := map[string]store.Object{}
	held := map[string]bool{}
	for _, w := range ws {
		if w.State == store.Retired {
			continue
		}
		kr, err := kindRev(w)
		if err != nil {
			return BackupSet{}, err
		}
		var calls []string
		FJSON(kr, w, kinds.WorkloadCalls, &calls)
		var ms []string
		for _, m := range FMounts(kr, w) {
			ms = append(ms, m.Volume)
		}
		h := FStr(kr, w, kinds.WorkloadHold)
		held[w.Name] = h != "" && h != "none"
		byName[w.Name] = w
		sw = append(sw, SetWorkload{Name: w.Name, Calls: calls, Mounts: ms})
	}
	find, keys := joinSets(sw)
	root := find("v:" + vol.Name)
	names := []string{}
	for _, x := range keys {
		if n, ok := strings.CutPrefix(x, "v:"); ok && find(x) == root {
			names = append(names, n)
		}
	}
	if !slices.Contains(names, vol.Name) {
		names = append(names, vol.Name)
	}
	var set BackupSet
	for _, n := range names {
		o := vol
		if n != vol.Name {
			if o, err = v.Object(vol.Tenant, k.Volume.Kind, n); err != nil {
				continue // a mount of a volume that does not exist joins nothing
			}
		}
		if o.State != store.Live {
			continue
		}
		kr, err := kindRev(o)
		if err != nil {
			return BackupSet{}, err
		}
		if FStr(kr, o, kinds.VolumeBackup) == "off" {
			continue
		}
		m := SetMember{Volume: o, Kind: kr}
		for _, w := range sw {
			if slices.Contains(w.Mounts, n) {
				m.Mounters = append(m.Mounters, SetMounter{Object: byName[w.Name], Held: held[w.Name]})
			}
		}
		set.Members = append(set.Members, m)
	}
	slices.SortFunc(set.Members, func(a, b SetMember) int { return a.Volume.ID.Compare(b.Volume.ID) })
	// The workloads the set joins: each in the volume's part, by its mounts or its calls.
	for _, w := range sw {
		if find("w:"+w.Name) == root {
			set.Workloads = append(set.Workloads, byName[w.Name])
		}
	}
	return set, nil
}

// Nodes are the nodes the members are fixed on, sorted, and each member's node, from its
// volume_node. A set on two nodes is backed up in parts, one instant each (decision 4).
func (s BackupSet) Nodes(v store.View, k Kinds) ([]string, map[ident.ID]string, error) {
	var out []string
	at := map[ident.ID]string{}
	for _, m := range s.Members {
		vn, ok, err := VolumeNodeRecord(v, k, m.Volume.ID)
		if err != nil {
			return nil, nil, err
		}
		if ok && Str(k.VolumeNode, vn, "state") == "fixed" {
			n := Str(k.VolumeNode, vn, "node")
			at[m.Volume.ID] = n
			if !slices.Contains(out, n) {
				out = append(out, n)
			}
		}
	}
	slices.Sort(out)
	return out, at, nil
}

// SetPart is a backup set's part on one node (plans/release-13.md, decisions 4 and 6): the
// members that may be backed up now, their lead, and the lead's run, if one is in flight.
type SetPart struct {
	Ready   []SetMember               // members on the node that may be backed up now, by identity
	Lead    SetMember                 // the lead; its Volume is zero when no member may be backed up
	Run     ident.ID                  // the lead's run in flight, zero when none
	Members []SetMember               // what the lead's run backs up: the lead, and each ready member with no run of its own
	Records map[ident.ID]store.Object // each member's volume_backup record, when it has one
}

// FindSetPart finds set's part on node. A member may be backed up now when it is fixed on node
// and the node reports it made, a workload that mounts it is not held, it is not being made
// from a backup, and no other store's backup holds its runs (R0308, as controller:backups
// reads it). The lead is the ready member with the smallest identity whose record names a run,
// or with none, the ready member with the smallest identity: so a run in flight keeps its lead
// until it ends. rk is the volume_backup kind; self is this store's identity and target the
// live backup target.
func FindSetPart(v store.View, k Kinds, rk kinds.KindRev, set BackupSet, node, self string, target BackupTarget) (SetPart, error) {
	p := SetPart{Records: map[ident.ID]store.Object{}}
	foreign := func(s string) bool { return s != "" && s != "none" && s != self && s != target.Continues }
	runs := map[ident.ID]ident.ID{}
	for _, m := range set.Members {
		id := m.Volume.ID
		rec, hasRec, err := VolumeBackupRecord(v, rk.Kind, id)
		if err != nil {
			return p, err
		}
		if hasRec {
			p.Records[id] = rec
		}
		vn, ok, err := VolumeNodeRecord(v, k, id)
		if err != nil {
			return p, err
		}
		if !ok || Str(k.VolumeNode, vn, "state") != "fixed" || Str(k.VolumeNode, vn, "node") != node || Str(k.VolumeNode, vn, "contents") != "existing" {
			continue
		}
		if len(m.Mounters) == 0 || m.AllHeld() {
			continue
		}
		if FStr(m.Kind, m.Volume, kinds.VolumeFromBackup) != "" && (!hasRec || Str(rk, rec, "made_from") == "") {
			continue
		}
		if hasRec && foreign(Str(rk, rec, "made_from_store")) && Str(rk, rec, "newest_at") == "" {
			continue
		}
		if d, open, err := OpenDiagnosisOf(v, k, id, "R0308"); err != nil {
			return p, err
		} else if open && foreign(Facts(k, d)["store"]) && target.Object.Index.Compare(d.Index) <= 0 {
			continue
		}
		if hasRec {
			runs[id], _ = ident.Parse(Str(rk, rec, "run"))
		}
		p.Ready = append(p.Ready, m)
	}
	for _, m := range p.Ready {
		if r := runs[m.Volume.ID]; !r.IsZero() {
			p.Lead, p.Run = m, r
			break
		}
	}
	if p.Lead.Volume.ID.IsZero() && len(p.Ready) > 0 {
		p.Lead = p.Ready[0]
	}
	for _, m := range p.Ready {
		if m.Volume.ID == p.Lead.Volume.ID || runs[m.Volume.ID].IsZero() {
			p.Members = append(p.Members, m)
		}
	}
	return p, nil
}

// Joined says whether the lead's run backs up more than one member: a set run.
func (p SetPart) Joined() bool { return len(p.Members) > 1 }

// BackupNowUnmounted is the reason a backup now of a volume that no workload mounts is refused:
// nothing writes to it, and it is not backed up (release 11). It is P0526's seventh reason,
// beside the six in kinds (release 13, N).
const BackupNowUnmounted = "no workload mounts it, so it is not backed up"

// WhyNotNow is why a backup of the member m cannot be taken now, in P0526's words, or "" when
// it can (release 13, N; decision 11). The rules are FindSetPart's, with the volume's backup and
// the target's: every workload that mounts it is held, which a volume restore does from its
// first step to its last; it is being made from a backup; its backup is off; there is no target;
// no node has made it; another store's backup holds its runs (R0308); or no workload mounts it.
// The hold comes first, so the words name the held workloads whatever else is true. rk is the
// volume_backup kind, self this store's identity and target the live backup target, if any.
func WhyNotNow(v store.View, k Kinds, rk kinds.KindRev, m SetMember, self string, target BackupTarget, hasTarget bool) (string, error) {
	id := m.Volume.ID
	if m.AllHeld() {
		var names []string
		for _, w := range m.Mounters {
			names = append(names, w.Object.Name)
		}
		slices.Sort(names)
		return strings.Replace(kinds.BackupNowHeld, "%s", strings.Join(names, ", "), 1), nil
	}
	var rec store.Object
	hasRec := false
	if !rk.Kind.IsZero() {
		var err error
		if rec, hasRec, err = VolumeBackupRecord(v, rk.Kind, id); err != nil {
			return "", err
		}
	}
	if FStr(m.Kind, m.Volume, kinds.VolumeFromBackup) != "" && (!hasRec || Str(rk, rec, "made_from") == "") {
		return kinds.BackupNowRestoring, nil
	}
	if FStr(m.Kind, m.Volume, kinds.VolumeBackup) == "off" {
		return kinds.BackupNowOff, nil
	}
	if !hasTarget {
		return kinds.BackupNowNoTarget, nil
	}
	vn, ok, err := VolumeNodeRecord(v, k, id)
	if err != nil {
		return "", err
	}
	if !ok || Str(k.VolumeNode, vn, "state") != "fixed" || Str(k.VolumeNode, vn, "contents") != "existing" {
		return kinds.BackupNowNotMade, nil
	}
	foreign := func(s string) bool { return s != "" && s != "none" && s != self && s != target.Continues }
	if hasRec && foreign(Str(rk, rec, "made_from_store")) && Str(rk, rec, "newest_at") == "" {
		return kinds.BackupNowR0308, nil
	}
	if d, open, err := OpenDiagnosisOf(v, k, id, "R0308"); err != nil {
		return "", err
	} else if open && foreign(Facts(k, d)["store"]) && target.Object.Index.Compare(d.Index) <= 0 {
		return kinds.BackupNowR0308, nil
	}
	if len(m.Mounters) == 0 {
		return BackupNowUnmounted, nil
	}
	return "", nil
}
