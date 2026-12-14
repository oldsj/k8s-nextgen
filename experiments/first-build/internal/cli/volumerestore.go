package cli

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// VolumeRestoreUsage is `volume restore`'s usage.
const VolumeRestoreUsage = "volume restore NAME... --from TIME|ID [--only] [--tenant T] [--plan] [--timeout D]   (TIME: RFC 3339, YYYY-MM-DD HH:MM in local time, or a span such as 24h for that long ago; ID: a backup's identifier, or 8 or more of its first characters, and with more than one NAME the backup set it is in. NAME... is every volume of a backup set, or --only restores those named alone. Exits 0 when restored, 2 when refused, 6 when a wait ended first: the same command run again finishes it)"

// `nextgen volume restore NAME... --from TIME|ID` (plans/one-application.md, decision 7 and
// slice R): yesterday's data back by one command. For each named volume it takes the newest
// backup at or before the time (or the backup named), then:
//
//  1. holds every workload that mounts one of them (hold: recovering), and waits until each
//     instance is held, its execution stopped;
//  2. deletes each volume, in one changeset that also takes the volumes out of the held
//     workloads' mounts (a live mount refuses the delete, P0301), and waits until each is
//     retired: its node has set the copy aside (the agent renames the logical volume to
//     ngv-aside-ID and never removes it; `nextgen volume aside` lists and removes it on the node
//     when a person asks) or the node was removed;
//  3. declares each volume again under its name, every field as it was and from_backup set to
//     the backup chosen, in one changeset that puts the mounts back, the workloads still held.
//     Its repository goes by tenant and name, so it is the same repository, and the new volume
//     is made on the held instance's node from that backup;
//  4. waits until each new volume's record says it was made from that backup (made_from);
//  5. lifts the hold.
//
// No backup is ordered between 1 and 5: controller:backups orders none while every workload
// that mounts a volume is held, while a volume is made from a backup, or while nothing mounts
// it (release 11). Every step is a changeset or a read: the command keeps nothing outside the
// store. A run that stops between 1 and 5 is finished by running it again; it finds where the
// last one stopped from the store alone (restoreState), and never deletes or declares again a
// volume that the first run declared again.
//
// It needs controller:instances to fix a pinned volume declared again while its workloads are
// held on the node the instance is on (volumeContents); without that, step 4 waits until
// --timeout.
//
// A backup set (plans/release-13.md, decision 9 and slice L): the volumes named come back from
// one instant when they can. For a time, it takes the newest backup set, by the store's records
// (newest_set), that holds a backup of every volume named at or before the time, and the plan
// says "one instant"; when no set holds them all, each volume's newest backup is taken and the
// plan says "NOT one instant", with each time and the gap. A newer backup of one volume that is
// not of that instant is named. --from ID with more than one volume takes the set that backup is
// in. Naming part of a backup set as it is declared now (the volumes of workloads joined by
// calls) is refused, with the names of the rest, unless --only is given; the plan then says the
// volumes will be from different instants. The store's record is what a restore chooses from:
// a backup the target holds and the store did not record is never chosen.
func VolumeRestore(args []string) int {
	fs := flag.NewFlagSet("volume restore", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root); default: the credential's tenant")
	from := fs.String("from", "", "the time to go back to, or a backup's identifier")
	planOnly := fs.Bool("plan", false, "show the plan and write nothing")
	only := fs.Bool("only", false, "restore the volumes named alone, though their backup set has others: they come back from another instant than the rest")
	timeout := fs.Duration("timeout", 30*time.Minute, "how long each wait lasts: the stop, the set-aside, the volumes made")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err == nil {
		err = cf.defaultTenant(tenant)
	}
	if err != nil || len(pos) == 0 || *from == "" || *tenant == "" || *timeout <= 0 {
		return usageErr("volume restore", "usage: "+VolumeRestoreUsage)
	}
	for i, n := range pos {
		if slices.Contains(pos[:i], n) {
			return usageErr("volume restore", fmt.Sprintf("volume %s is named twice", n))
		}
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	r := &volRestore{c: c, t: TenantPath(*tenant), timeout: *timeout, only: *only}
	r.cx = cx
	if err := r.read(pos, *from); err != nil {
		var no refusal
		if errors.As(err, &no) {
			fmt.Fprintf(Err, "volume restore: refused, and nothing was written: %s\n", no.msg)
			return ExitRejected
		}
		return fail(err)
	}
	r.printPlan()
	if *planOnly {
		fmt.Fprintln(Out, "  nothing is written: this is the plan (--plan)")
		return ExitOK
	}
	return r.run()
}

// refusal is a restore that is not begun: nothing is written. Or, from run, a changeset that
// admission refused: codes are its rejections' codes.
type refusal struct {
	msg   string
	codes []string
}

func (r refusal) Error() string { return r.msg }

func refuse(format string, a ...any) error { return refusal{msg: fmt.Sprintf(format, a...)} }

// waitEnded is a wait that reached --timeout. Nothing is lost: the workloads stay held.
type waitEnded struct{ msg string }

func (w waitEnded) Error() string { return w.msg }

// The states a named volume is found in, from the store alone (restoreState).
const (
	restoreFresh    = "fresh"   // live, as it is: deleted and declared again
	restoreDeleted  = "deleted" // an earlier run deleted it and did not declare it again
	restoreMaking   = "making"  // declared again from its backup, not yet made
	restoreMade     = "made"    // declared again and made; the hold is not yet lifted
	restoreAsideFmt = "ngv-aside-%s"
	// restoreHold is the hold the workloads are given from step 1 to step 5.
	restoreHold = "recovering"
)

// rbackup is one backup of a volume that this store recorded.
type rbackup struct {
	id, at, store string
	set           string // the backup set it was taken in (newest_set), "" alone or not known
	t             time.Time
	own           bool // taken of this identity, not one it was made from
}

type rmount struct {
	Volume string `json:"volume"`
	Path   string `json:"path"`
}

// rworkload is a workload that mounts one of the named volumes.
type rworkload struct {
	name    string
	mounts  []rmount // the mounts it runs with once restored: as they are, or as they were before an earlier run took them out
	held    bool
	node    string           // its instance's node
	secrets map[string]int64 // the secrets it runs, each with the version it runs (0: none recorded)
	then    map[string]int64 // the same at the time of the earliest backup chosen for a volume it mounts, nil when not read
}

// rvolume is one named volume.
type rvolume struct {
	name          string
	old           api.Object // the volume whose copy is set aside
	cur           api.Object // the volume declared again, once it is
	node          string     // the node old is fixed on
	pick          rbackup
	state         string
	listed, newer int64
	// For a time: every backup of the identity that held the data then (cands), and those at or
	// before the time (before). alone is a newer backup at or before the time than pick, not of
	// the one instant chosen.
	cands, before []rbackup
	alone         rbackup
	// live and last: the live volume of this name, and the newest that is not live.
	live, last       api.Object
	hasLive, hasLast bool
}

type volRestore struct {
	c       *api.Client
	cx      context.Context
	t       string
	timeout time.Duration
	named   []string  // the volumes named, as given
	from    string    // --from, as given
	at      time.Time // --from as a time; zero when it names a backup
	byID    string
	vols    []*rvolume
	ws      []*rworkload
	others  []string // the tenant's live volumes not named, for the plan's "not brought back"
	only    bool     // --only: part of a backup set may be named
	// instant is the backup set every volume comes back from, and instantAt its time; "" when
	// the volumes do not come back from one instant (or one volume is named).
	instant, instantAt string
	rest               []string // with --only: the volumes of the named volumes' sets not named
	spans              []string // the nodes the named volumes' sets are fixed on, when more than one
	// contents is each file_content a held workload's files refer to, read once: its text and
	// its base64 (declaredFiles).
	contents map[string][2]string
}

// read finds each volume, its backup, its state and the workloads that mount it. It writes
// nothing, and refuses (refusal) what the restore cannot do.
func (r *volRestore) read(names []string, from string) error {
	r.named, r.from = names, from
	t, id, ok := parseRestoreFrom(from, time.Now())
	if !ok {
		return refuse("--from %q is neither a time (RFC 3339, YYYY-MM-DD HH:MM in local time, or a span such as 24h for that long ago) nor a backup's identifier (8 or more hexadecimal characters)", from)
	}
	r.at, r.byID = t, id
	cx := r.cx
	vols, err := r.c.Objects(cx, r.t, "volume")
	if err != nil {
		return err
	}
	recs, err := r.c.Objects(cx, r.t, "volume_backup")
	if err != nil {
		return err
	}
	nodes, err := r.c.Objects(cx, r.t, "volume_node")
	if err != nil {
		return err
	}
	ws, err := r.c.Objects(cx, r.t, "workload")
	if err != nil {
		return err
	}
	insts, err := r.c.Objects(cx, r.t, "instance")
	if err != nil {
		return err
	}
	recordOf := func(volID ident.ID) (api.Object, bool) {
		for _, o := range recs {
			if ostr(o, "volume") == volID.String() && o.State == "live" {
				return o, true
			}
		}
		return api.Object{}, false
	}
	nodeOf := func(volID ident.ID) string {
		for _, o := range nodes {
			if ostr(o, "volume") == volID.String() {
				return ostr(o, "node")
			}
		}
		return ""
	}
	byName := map[string]*rworkload{}
	mounter := func(w api.Object, mounts []rmount, held bool) {
		if byName[w.Name] != nil {
			return
		}
		rw := &rworkload{name: w.Name, mounts: mounts, held: held, secrets: osecrets(w)}
		for _, in := range insts {
			if ostr(in, "workload") == w.ID.String() {
				rw.node = ostr(in, "node")
			}
		}
		byName[w.Name] = rw
		r.ws = append(r.ws, rw)
	}
	for _, name := range names {
		v := &rvolume{name: name}
		for _, o := range vols {
			if o.Name != name {
				continue
			}
			if o.State == "live" {
				v.live, v.hasLive = o, true
			} else if !v.hasLast || o.Index.Compare(v.last.Index) > 0 {
				v.last, v.hasLast = o, true
			}
		}
		if !v.hasLive && !v.hasLast {
			return refuse("tenant %s has no volume %s", r.t, name)
		}
		r.vols = append(r.vols, v)
	}
	// The backups: the one named and, for more than one volume, its set; or for a time, the
	// newest backup set that holds every volume named, else each volume's newest.
	if err := r.choose(recs, recordOf); err != nil {
		return err
	}
	for _, v := range r.vols {
		name, live, last, hasLive, hasLast := v.name, v.live, v.last, v.hasLive, v.hasLast
		switch {
		case hasLive:
			if c := ostr(live, "class"); c != "pinned" {
				return refuse("volume %s is %s: only a pinned volume is made again on its node", name, c)
			}
			fb := ostr(live, "from_backup")
			rec, _ := recordOf(live.ID)
			made := ostr(rec, "made_from")
			v.old, v.state = live, restoreFresh
			switch {
			case fb != "" && fb == v.pick.id && hasLast:
				// Declared again from this backup by an earlier run (its first revision and the
				// held workloads' were one changeset), or a person's own declaration.
				if made != fb {
					v.state, v.cur, v.old = restoreMaking, live, last
				} else if r.sameChangeset(ws, live) {
					v.state, v.cur, v.old = restoreMade, live, last
				}
			case fb != "" && made != fb:
				// One restore at a time: another restore, or a declaration, asked for another
				// backup, and the volume is not made from it yet.
				return r.underWay(name, live, fb, false, recs)
			case fb != "" && hasLast && r.sameChangeset(ws, live):
				// Made from another backup, and the workloads that mount it are still held by the
				// restore that declared it: that restore has not lifted its hold.
				return r.underWay(name, live, fb, true, recs)
			}
		default:
			// Deleted by an earlier run that stopped before it declared the volume again: the
			// changeset that deleted it also took it out of a held workload's mounts.
			cs, err := r.retiredBy(last)
			if err != nil {
				return err
			}
			found := false
			for _, w := range ws {
				if w.State != "live" || !isHeld(w) {
					continue
				}
				before, ok, err := r.mountsBefore(w, cs, name)
				if err != nil {
					return err
				}
				if ok {
					found = true
					mounter(w, before, true)
				}
			}
			if !found {
				return refuse("volume %s is not live: it was deleted at index %s, and no unfinished restore took it out of a held workload's mounts; declare it again to make it", name, last.Index)
			}
			v.old, v.state = last, restoreDeleted
		}
		v.node = nodeOf(v.old.ID)
	}
	// Part of a backup set as it is declared now: refused unless --only. Checked only when no
	// earlier run of this restore has begun, since a run takes the volumes out of the mounts.
	if err := r.wholeSets(); err != nil {
		return err
	}
	// The tenant's other live volumes: a restore does not bring them back.
	for _, o := range vols {
		if o.State == "live" && !slices.Contains(names, o.Name) && !slices.Contains(r.others, o.Name) {
			r.others = append(r.others, o.Name)
		}
	}
	sort.Strings(r.others)
	// The workloads that mount the volumes now.
	for _, w := range ws {
		if w.State != "live" {
			continue
		}
		ms := omounts(w)
		for _, v := range r.vols {
			if slices.ContainsFunc(ms, func(m rmount) bool { return m.Volume == v.name }) {
				mounter(w, ms, isHeld(w))
				break
			}
		}
	}
	// A volume no workload mounts is fixed on no node once declared again, so nothing would
	// make it: step 4 would wait until --timeout with the volume deleted and not made.
	for _, v := range r.vols {
		mounted := slices.ContainsFunc(r.ws, func(w *rworkload) bool {
			return slices.ContainsFunc(w.mounts, func(m rmount) bool { return m.Volume == v.name })
		})
		if v.state == restoreFresh && !mounted {
			return refuse("volume %s is mounted by no workload, so once declared again no node would make it from its backup: declare a workload that mounts it first", v.name)
		}
	}
	sort.Slice(r.ws, func(i, j int) bool { return r.ws[i].name < r.ws[j].name })
	// The secrets' versions each workload ran at the time of the earliest backup chosen for a
	// volume it mounts, for the plan's "not brought back". A workload not there then has none.
	for _, w := range r.ws {
		if len(w.secrets) == 0 {
			continue
		}
		var first time.Time
		for _, m := range w.mounts {
			for _, v := range r.vols {
				if v.name == m.Volume && (first.IsZero() || v.pick.t.Before(first)) {
					first = v.pick.t
				}
			}
		}
		if first.IsZero() {
			continue
		}
		if o, err := r.c.ObjectAt(cx, r.t, "workload", w.name, first.UTC().Format(time.RFC3339Nano)); err == nil {
			w.then = osecrets(o)
		}
	}
	return nil
}

// choose sets each named volume's pick, among the backups this store recorded. For --from ID:
// that backup and, for more than one volume, each other volume's backup in the same set. For a
// time: each volume's newest at or before it, of the volume that held the data then; for more
// than one volume, the newest backup set that holds every one of them at or before the time,
// when there is one (oneInstant).
func (r *volRestore) choose(recs []api.Object, recordOf func(ident.ID) (api.Object, bool)) error {
	cx := r.cx
	// Every backup recorded of a volume of each name, of every identity it had, with its set.
	known := map[string][]rbackup{}
	for _, v := range r.vols {
		bs, err := r.recorded(v.name, recs)
		if err != nil {
			return err
		}
		known[v.name] = bs
	}
	if r.byID != "" {
		return r.chooseByID(known)
	}
	at := r.at.UTC().Format(time.RFC3339Nano)
	for _, v := range r.vols {
		name := v.name
		then, err := r.c.ObjectAt(cx, r.t, "volume", name, at)
		var se *api.StatusError
		if errors.As(err, &se) && (se.Code == 404 || se.Code == 400) {
			return refuse("volume %s did not exist at %s, so no backup of it was taken at or before then%s", name, at, r.oldest(name, recs))
		}
		if err != nil {
			return err
		}
		rec, ok := recordOf(then.ID)
		if ok {
			if v.cands, err = r.backupsOf(rec); err != nil {
				return err
			}
		}
		for i, b := range v.cands {
			// The backup a volume was made from carries no set in its record: the record of the
			// identity it was taken of does.
			if b.set == "" {
				if k, ok := findBackup(known[name], b.id); ok {
					v.cands[i].set = k.set
				}
			}
		}
		for _, b := range v.cands {
			if !b.t.After(r.at) {
				v.before = append(v.before, b)
				if v.pick.id == "" || b.t.After(v.pick.t) {
					v.pick = b
				}
			}
		}
		if v.pick.id == "" {
			return refuse("no backup of volume %s was taken at or before %s%s", name, at, r.oldest(name, recs))
		}
		// The target lists only the newest backups (backup_keep): one older than the number it
		// listed at its last run may be gone from it.
		v.listed = oint(rec, "listed")
	}
	if len(r.vols) > 1 {
		r.oneInstant()
	}
	for _, v := range r.vols {
		for _, b := range v.cands {
			if b.own && b.t.After(v.pick.t) {
				v.newer++
			}
		}
	}
	return nil
}

// oneInstant takes, for a time and more than one volume, the newest backup set that holds a
// backup of every volume named at or before the time, by the store's records (newest_set). With
// none, each volume keeps its newest, and the plan says NOT one instant. A volume whose newest
// backup at or before the time is newer than the set's keeps it as alone, for the plan.
func (r *volRestore) oneInstant() {
	var best rbackup
	for _, c := range r.vols[0].before {
		if c.set == "" || (best.id != "" && !c.t.After(best.t)) {
			continue
		}
		all := true
		for _, v := range r.vols[1:] {
			if !slices.ContainsFunc(v.before, func(b rbackup) bool { return b.set == c.set }) {
				all = false
				break
			}
		}
		if all {
			best = c
		}
	}
	if best.id == "" {
		return
	}
	r.instant, r.instantAt = best.set, best.at
	for _, v := range r.vols {
		newest := v.pick
		for _, b := range v.before {
			if b.set == best.set {
				v.pick = b
			}
		}
		if newest.t.After(v.pick.t) {
			v.alone = newest
		}
	}
}

// chooseByID takes the backup --from names and, for more than one volume, the backup of each
// other volume in the same set. A backup taken alone names no backup of another volume, and a
// set that holds no backup of a volume named cannot be restored as one: both are refused.
func (r *volRestore) chooseByID(known map[string][]rbackup) error {
	type hit struct {
		v *rvolume
		b rbackup
	}
	var hits []hit
	var names []string
	for _, v := range r.vols {
		names = append(names, v.name)
		for _, b := range known[v.name] {
			if strings.HasPrefix(b.id, r.byID) && !slices.ContainsFunc(hits, func(h hit) bool { return h.b.id == b.id }) {
				hits = append(hits, hit{v, b})
			}
		}
	}
	switch {
	case len(hits) == 0:
		return refuse("this store recorded no backup %s of volume %s", r.byID, strings.Join(names, " or "))
	case len(hits) > 1:
		return refuse("%s names %d backups of volume %s: give more of its characters", r.byID, len(hits), strings.Join(names, " or "))
	}
	h := hits[0]
	h.v.pick = h.b
	if len(r.vols) == 1 {
		return nil
	}
	if h.b.set == "" {
		return refuse("backup %s of volume %s was taken alone, in no backup set, so it names no backup of the other volumes named: give a time, or name %s alone (with --only if its backup set has others)", h.b.id, h.v.name, h.v.name)
	}
	r.instant, r.instantAt = h.b.set, h.b.at
	for _, v := range r.vols {
		if v == h.v {
			continue
		}
		var pick rbackup
		for _, b := range known[v.name] {
			if b.set == h.b.set {
				pick = b
			}
		}
		if pick.id == "" {
			return refuse("backup %s of volume %s was taken in backup set %s, which holds no backup of volume %s that this store recorded (it was left out of that run): give a time, or name the volumes that set holds", h.b.id, h.v.name, h.b.set, v.name)
		}
		v.pick = pick
	}
	return nil
}

// recorded is every backup the records of a volume of this name name over their histories, of
// every identity it had (backupsOf), each once, with the set it was taken in.
func (r *volRestore) recorded(name string, recs []api.Object) ([]rbackup, error) {
	var out []rbackup
	for _, o := range recs {
		if o.Name != name {
			continue
		}
		bs, err := r.backupsOf(o)
		if err != nil {
			return nil, err
		}
		for _, b := range bs {
			if i := slices.IndexFunc(out, func(k rbackup) bool { return k.id == b.id }); i >= 0 {
				if out[i].set == "" {
					out[i].set = b.set
				}
				continue
			}
			out = append(out, b)
		}
	}
	return out, nil
}

func findBackup(bs []rbackup, id string) (rbackup, bool) {
	for _, b := range bs {
		if b.id == id {
			return b, true
		}
	}
	return rbackup{}, false
}

// wholeSets refuses a restore that names part of a backup set, as the set is declared now (the
// volumes of one tenant whose workloads are joined by calls; view volume), unless --only is
// given; with it, the plan names the rest. It also notes when the sets are fixed on more than
// one node. It reads nothing once an earlier run of this restore has begun.
func (r *volRestore) wholeSets() error {
	for _, v := range r.vols {
		if v.state != restoreFresh {
			return nil
		}
	}
	for _, v := range r.vols {
		vv, err := r.c.ViewVolume(r.cx, r.t, v.name)
		if err != nil {
			return err
		}
		var rest []string
		for _, m := range vv.Set {
			if !slices.ContainsFunc(r.vols, func(n *rvolume) bool { return n.name == m.Name }) {
				rest = append(rest, m.Name)
				if !slices.Contains(r.rest, m.Name) {
					r.rest = append(r.rest, m.Name)
				}
			}
			if m.Node != "" && !slices.Contains(r.spans, m.Node) {
				r.spans = append(r.spans, m.Node)
			}
		}
		if len(rest) > 0 && !r.only {
			all := append([]string{}, r.named...)
			all = append(all, rest...)
			return refuse("volume %s is backed up in one backup set with %s, so restored alone it would come back from another instant than %s, which stays as it is now: name every volume of the set (nextgen volume restore %s --from %s), or give --only to restore %s alone",
				v.name, strings.Join(rest, ", "), strings.Join(rest, ", "), strings.Join(all, " "), r.from, strings.Join(r.named, ", "))
		}
	}
	sort.Strings(r.rest)
	if len(r.spans) < 2 {
		r.spans = nil
	}
	sort.Strings(r.spans)
	return nil
}

// oldest says, for a refusal, the oldest backup of a volume of this name this store recorded.
func (r *volRestore) oldest(name string, recs []api.Object) string {
	var first rbackup
	for _, o := range recs {
		if o.Name != name {
			continue
		}
		bs, err := r.backupsOf(o)
		if err != nil {
			return ""
		}
		for _, b := range bs {
			if first.id == "" || b.t.Before(first.t) {
				first = b
			}
		}
	}
	if first.id == "" {
		return "; this store recorded no backup of it"
	}
	return fmt.Sprintf("; the oldest backup of it this store recorded is %s, taken %s", first.id, first.at)
}

// backupsOf lists the backups one volume_backup record names over its history: each newest
// good backup with the set it was taken in (newest_set), and the backup the volume was made from.
func (r *volRestore) backupsOf(rec api.Object) ([]rbackup, error) {
	hist, err := r.c.History(r.cx, rec.ID.String())
	if err != nil {
		return nil, err
	}
	var out []rbackup
	add := func(id, at, store, set string, own bool) {
		if id == "" {
			return
		}
		if i := slices.IndexFunc(out, func(b rbackup) bool { return b.id == id }); i >= 0 {
			if out[i].set == "" {
				out[i].set = set
			}
			return
		}
		t, err := time.Parse(time.RFC3339Nano, at)
		if err != nil {
			return
		}
		out = append(out, rbackup{id: id, at: at, store: store, set: set, t: t, own: own})
	}
	for _, o := range hist {
		add(ostr(o, "newest"), ostr(o, "newest_at"), "", ostr(o, "newest_set"), true)
		add(ostr(o, "made_from"), ostr(o, "made_from_at"), ostr(o, "made_from_store"), "", false)
	}
	return out, nil
}

// sameChangeset says whether the volume and every live workload that mounts it were last
// written by one changeset, held: as step 3 leaves them.
func (r *volRestore) sameChangeset(ws []api.Object, vol api.Object) bool {
	n := 0
	for _, w := range ws {
		if w.State != "live" || !slices.ContainsFunc(omounts(w), func(m rmount) bool { return m.Volume == vol.Name }) {
			continue
		}
		if w.Changeset != vol.Changeset || !isHeld(w) {
			return false
		}
		n++
	}
	return n > 0
}

// underWay refuses this run for volume name, whose restore under way chose another backup: one
// restore at a time (plans/one-application.md, "Build log: one restore at a time"). live is the
// volume that restore declared again, from backup fb; made says it is made from it and the
// workloads that mount it are still held, that restore's hold not yet lifted. Nothing is written.
func (r *volRestore) underWay(name string, live api.Object, fb string, made bool, recs []api.Object) error {
	state := "and no node has made it from that backup yet"
	if made {
		state = "and it is made from that backup, but the workloads that mount it are still held by that restore, which has not lifted its hold"
	}
	return refuse("a restore of volume %s is under way: it was declared at index %s to be made from backup %s%s, %s. "+
		"One restore of a volume runs at a time: the command that began it, run again with the same --from, finishes it (for volume %s alone, --from %s names that backup); "+
		"this command's --from %s chooses another backup, and is refused until that restore has ended or been finished",
		name, live.Index, fb, r.backupTime(name, fb, recs), state, name, fb, r.from)
}

// backupTime is ", taken TIME" for backup id of a volume named name, from the records this store
// keeps, or "" when none names it.
func (r *volRestore) backupTime(name, id string, recs []api.Object) string {
	for _, o := range recs {
		if o.Name != name {
			continue
		}
		bs, err := r.backupsOf(o)
		if err != nil {
			return ""
		}
		for _, b := range bs {
			if b.id == id {
				return ", taken " + b.at
			}
		}
	}
	return ""
}

// retiredBy is the changeset that deleted a volume.
func (r *volRestore) retiredBy(vol api.Object) (ident.ID, error) {
	hist, err := r.c.History(r.cx, vol.ID.String())
	if err != nil {
		return ident.ID{}, err
	}
	for _, o := range hist {
		if o.State == "retiring" && !o.Changeset.IsZero() {
			return o.Changeset, nil
		}
	}
	return ident.ID{}, refuse("volume %s is not live, and its history names no changeset that deleted it", vol.Name)
}

// mountsBefore finds the revision of w that changeset cs wrote, and returns the mounts of the
// revision before it when that one mounted the volume name and cs's did not.
func (r *volRestore) mountsBefore(w api.Object, cs ident.ID, name string) ([]rmount, bool, error) {
	hist, err := r.c.History(r.cx, w.ID.String())
	if err != nil {
		return nil, false, err
	}
	has := func(o api.Object) bool {
		return slices.ContainsFunc(omounts(o), func(m rmount) bool { return m.Volume == name })
	}
	for i := 1; i < len(hist); i++ {
		if hist[i].Changeset == cs && has(hist[i-1]) && !has(hist[i]) {
			return omounts(hist[i-1]), true, nil
		}
	}
	return nil, false, nil
}

func (r *volRestore) printPlan() {
	if r.byID != "" {
		fmt.Fprintf(Out, "volume restore in %s, from backup %s\n", r.t, r.byID)
	} else {
		fmt.Fprintf(Out, "volume restore in %s, to the newest backup at or before %s\n", r.t, r.at.UTC().Format(time.RFC3339Nano))
	}
	first, last := r.vols[0].pick, r.vols[0].pick
	for _, v := range r.vols {
		fmt.Fprintf(Out, "  volume %s: backup %s, taken %s; every write to %s after then is lost\n", v.name, v.pick.id, v.pick.at, v.name)
		if !v.pick.own {
			fmt.Fprintf(Out, "    it is the backup the volume was made from when it was last declared%s\n", map[bool]string{true: ", by store " + v.pick.store}[v.pick.store != ""])
		}
		if v.alone.id != "" {
			fmt.Fprintf(Out, "    a newer backup of %s, %s, taken %s, is not of one instant with the other volumes' backups, and is not taken\n", v.name, v.alone.id, v.alone.at)
		}
		if v.listed > 0 && v.newer >= v.listed {
			fmt.Fprintf(Out, "    the target listed %d backups of %s at its last run, and %d are newer than this one: it may have been pruned (backup_keep), and then the node cannot make %s from it\n", v.listed, v.name, v.newer, v.name)
		}
		switch v.state {
		case restoreDeleted:
			fmt.Fprintf(Out, "    an earlier run deleted it and stopped before it declared it again: this run declares it again\n")
		case restoreMaking:
			fmt.Fprintf(Out, "    an earlier run declared it again from this backup and stopped: this run waits until it is made, and does not start another restore\n")
		case restoreMade:
			fmt.Fprintf(Out, "    an earlier run declared it again from this backup, and it is made: this run lifts the hold\n")
		}
		if v.pick.t.Before(first.t) {
			first = v.pick
		}
		if v.pick.t.After(last.t) {
			last = v.pick
		}
	}
	switch {
	case len(r.vols) > 1 && r.instant != "":
		fmt.Fprintf(Out, "  one instant: every volume comes back from backup set %s, taken %s (gap between the volumes' backups: 0s)\n", r.instant, r.instantAt)
	case len(r.vols) > 1:
		var each []string
		for _, v := range r.vols {
			each = append(each, v.name+" taken "+v.pick.at)
		}
		fmt.Fprintf(Out, "  NOT one instant: no backup set this store recorded holds a backup of each of %s at or before the time, so each comes back from its own newest backup: %s; gap between the volumes' backups: %s, from %s to %s: the volumes come back from moments that far apart\n",
			r.volNamesAll(), strings.Join(each, ", "), last.t.Sub(first.t).Round(time.Millisecond), first.at, last.at)
	}
	if len(r.rest) > 0 {
		fmt.Fprintf(Out, "  --only: %s restored alone; %s, of the same backup set, stays as it is now, so the two will be from different instants\n", r.volNamesAll(), strings.Join(r.rest, ", "))
	}
	if len(r.spans) > 0 {
		fmt.Fprintf(Out, "  the backup set spans nodes %s: each node's part is backed up at its own instant, so the parts do not come back from one\n", strings.Join(r.spans, " and "))
	}
	if len(r.ws) == 0 {
		fmt.Fprintln(Out, "  stops: no workload; none mounts these volumes")
	}
	for _, w := range r.ws {
		var on []string
		for _, m := range w.mounts {
			if slices.ContainsFunc(r.vols, func(v *rvolume) bool { return v.name == m.Volume }) {
				on = append(on, m.Volume+" at "+m.Path)
			}
		}
		already := ""
		if w.held {
			already = "; it is held already, and its hold is lifted at the end"
		}
		fmt.Fprintf(Out, "  stops: workload %s (mounts %s), held (recovering) with its stop grace until every volume is made, then started again%s\n", w.name, strings.Join(on, ", "), already)
	}
	for _, v := range r.vols {
		node := v.node
		if node == "" {
			node = "(no node: it was never made)"
		}
		fmt.Fprintf(Out, "  set aside, never deleted: the present copy of %s (volume %s) on node %s, as logical volume %s\n", v.name, v.old.ID, node, fmt.Sprintf(restoreAsideFmt, v.old.ID))
	}
	r.printRoom()
	fmt.Fprintln(Out, "  no backup is ordered between the hold and the lift")
	r.printNotBack()
}

// printNotBack says what a restore does not bring back, with only the lines that apply to what is
// named (plans/one-application.md, "Build log: one restore at a time").
func (r *volRestore) printNotBack() {
	fmt.Fprintln(Out, "  not brought back:")
	fmt.Fprintln(Out, "    writes to each volume after its backup's time, as above")
	fmt.Fprintln(Out, "    the declarations: every volume, workload and secret stays as it is declared now; a change since the backups, such as a size, a backup period, an image or a command, stays")
	if l := r.secretLine(); l != "" {
		fmt.Fprintln(Out, "    "+l)
	}
	if len(r.others) > 0 {
		var stops []string
		for _, w := range r.ws {
			for _, m := range w.mounts {
				if slices.Contains(r.others, m.Volume) {
					stops = append(stops, fmt.Sprintf("%s (which %s mounts)", m.Volume, w.name))
				}
			}
		}
		also := ""
		if len(stops) > 0 {
			also = "; they stop with their workloads, and start again on them as they are: " + strings.Join(stops, ", ")
		}
		fmt.Fprintf(Out, "    volumes not named: %s, each as it is now%s\n", strings.Join(r.others, ", "), also)
	}
	if len(r.ws) > 0 {
		fmt.Fprintln(Out, "    what the workloads keep outside these volumes, or sent elsewhere since the backups (to another service, by mail), stays as it is")
	}
}

// secretLine is the plan's line for the secrets the stopped workloads run, or "" when they run
// none. A secret stays at the version run now; a copy of it kept inside a restored volume, as a
// database keeps its own password, comes back as it was at the backup.
func (r *volRestore) secretLine() string {
	type use struct {
		by        []string
		now, then int64
		changed   bool
	}
	uses := map[string]*use{}
	var names []string
	for _, w := range r.ws {
		for s, ver := range w.secrets {
			u := uses[s]
			if u == nil {
				u = &use{now: ver}
				uses[s] = u
				names = append(names, s)
			}
			u.by = append(u.by, w.name)
			if t, ok := w.then[s]; ok && t != ver {
				u.then, u.changed = t, true
			}
		}
	}
	if len(names) == 0 {
		return ""
	}
	sort.Strings(names)
	var parts []string
	for _, s := range names {
		u := uses[s]
		p := s
		if u.now > 0 {
			p += fmt.Sprintf(" version %d", u.now)
		}
		p += " (run by " + strings.Join(u.by, ", ")
		if u.changed && u.then > 0 {
			p += fmt.Sprintf("; version %d at the backup's time", u.then)
		}
		parts = append(parts, p+")")
	}
	return "secrets stay at the version each workload runs now: " + strings.Join(parts, ", ") +
		"; a copy of a secret kept inside a restored volume, as a database keeps its own password, comes back as it was at the backup: the workload's start must set it again from the secret, or a person must, after the restore"
}

// printRoom says how much free room each node's volume group needs for the volumes this run
// makes again. A copy set aside keeps its room, so each new volume needs its whole size beside
// it. The store does not hold a group's free room, and no report of a node carries it, so the
// plan cannot check it: a node with too little makes nothing and tries again every 2 s (the
// agent's volRetry), with the workloads held, and the wait says so in the node's words
// (madeAll).
func (r *volRestore) printRoom() {
	need := map[string]int64{}
	names := map[string][]string{}
	var nodes []string
	for _, v := range r.vols {
		if v.state != restoreFresh && v.state != restoreDeleted {
			continue // declared again already: the node has it, or is making it
		}
		n := v.node
		if n == "" {
			n = "(its node)"
		}
		if _, ok := need[n]; !ok {
			nodes = append(nodes, n)
		}
		size := oint(v.old, "size")
		need[n] += size
		names[n] = append(names[n], fmt.Sprintf("%s %s", v.name, diag.Bytes(size)))
	}
	for _, n := range nodes {
		fmt.Fprintf(Out, "  room: node %s needs %s free in its volume group to make %s again, beside the present copies, which keep their room once set aside; "+
			"with less, the node makes nothing, tries again every 2 s, and the workloads stay held until there is room (on the node, as root, `nextgen volume aside list` shows the room free and the copies set aside, and `nextgen volume aside remove NAME` frees one's room)\n",
			n, diag.Bytes(need[n]), strings.Join(names[n], ", "))
	}
}

// run carries the restore out, from the state read to the lift. Each step is skipped when an
// earlier run did it.
func (r *volRestore) run() int { return r.runFrom(0, false) }

// runFrom is run. depth counts the times this run read the store again because another run of
// the same restore changed it first (follow); wrote says a changeset of this run was committed.
func (r *volRestore) runFrom(depth int, wrote bool) int {
	heldBefore := len(r.ws) > 0 && r.ws[0].held
	stop := func(err error) int {
		var we waitEnded
		var no refusal
		code := ExitRejected
		changed := false // admission refused a changeset of this run for what the store holds now
		switch {
		case errors.As(err, &we):
			fmt.Fprintf(Err, "volume restore: %s\n", we.msg)
			code = ExitStillProgressing
		case errors.As(err, &no):
			fmt.Fprintf(Err, "volume restore: refused: %s\n", no.msg)
			changed = len(no.codes) > 0 && !slices.ContainsFunc(no.codes, func(c string) bool { return strings.HasPrefix(c, "A") })
		default:
			code = fail(fmt.Errorf("volume restore: %w", err))
		}
		switch {
		case changed && !wrote && heldBefore:
			// The workloads were held when this run read the store, and its first change was
			// refused: the store changed under it, as another restore of these volumes changes
			// it. Run again after that one's lift, the command starts another restore.
			fmt.Fprintln(Err, "nothing was written by this run, and the workloads stay held: the store changed after this run read it, as it does while another `nextgen volume restore` of these volumes is under way; "+
				"wait for that one to end (it prints \"restored in\" and lifts the hold), and do not run this command again while it runs: run after its lift, it starts another restore")
		case wrote || heldBefore:
			fmt.Fprintln(Err, "nothing is lost: the workloads stay held, and the same command run again finishes this restore")
		default:
			fmt.Fprintln(Err, "nothing was written")
		}
		return code
	}
	// From the first change on, a stop leaves the workloads held, and the same command finishes
	// the restore from the store alone. A hold lifted by hand starts them with no volume.
	if depth == 0 {
		fmt.Fprintln(Out, "if this command is interrupted, run the same command again: it finishes this restore; do not lift the hold by hand, which starts the workloads without their volumes")
	}
	// One restore at a time: admission refused a step because the store changed after this run
	// read it, as another run of volume restore of these volumes changes it.
	under := func(err error) bool {
		var no refusal
		return depth < 3 && errors.As(err, &no) && len(no.codes) > 0 && !slices.ContainsFunc(no.codes, func(c string) bool { return strings.HasPrefix(c, "A") })
	}
	// 1. The hold.
	var changes []admission.Change
	for _, w := range r.ws {
		if w.held {
			continue
		}
		o, err := r.c.Object(r.cx, r.t, "workload", w.name)
		if err != nil {
			return stop(err)
		}
		put, err := r.workloadPut(o, nil, restoreHold)
		if err != nil {
			return stop(err)
		}
		changes = append(changes, put)
	}
	if len(changes) > 0 {
		at, err := r.apply("the hold", changes)
		if err != nil {
			return stop(err)
		}
		if at.IsZero() {
			fmt.Fprintf(Out, "held already, by another run's change: nothing to write: %s\n", r.names())
		} else {
			wrote = true
			fmt.Fprintf(Out, "held at index %s: %s\n", at, r.names())
		}
	} else if len(r.ws) > 0 {
		fmt.Fprintf(Out, "held already: %s\n", r.names())
	}
	if err := r.wait("each held workload's instance to stop", r.stopped); err != nil {
		return stop(err)
	}
	r.testExit("held")
	// 2. Each fresh volume deleted, out of the mounts, and set aside by its node.
	changes = nil
	fresh := map[string]bool{}
	for _, v := range r.vols {
		if v.state == restoreFresh {
			fresh[v.name] = true
		}
	}
	if len(fresh) > 0 {
		// The volumes are still the ones this run read: another run may have deleted one and
		// declared it again since, and this delete would take that one.
		if why, err := r.moved(fresh); err != nil {
			return stop(err)
		} else if why != "" && depth < 3 {
			return r.follow(depth, wrote, why)
		}
		for _, w := range r.ws {
			o, err := r.c.Object(r.cx, r.t, "workload", w.name)
			if err != nil {
				return stop(err)
			}
			var keep []rmount
			for _, m := range omounts(o) {
				if !fresh[m.Volume] {
					keep = append(keep, m)
				}
			}
			put, err := r.workloadPut(o, &keep, restoreHold)
			if err != nil {
				return stop(err)
			}
			changes = append(changes, put)
		}
		for _, v := range r.vols {
			if fresh[v.name] {
				changes = append(changes, admission.Change{Op: "delete", Kind: "volume", Name: v.name})
			}
		}
		at, err := r.apply("the delete", changes)
		if under(err) {
			return r.follow(depth, wrote, err.Error())
		}
		if err != nil {
			return stop(err)
		}
		wrote = true
		fmt.Fprintf(Out, "deleted at index %s, each to be set aside by its node: %s\n", at, r.volNames(restoreFresh))
		for _, v := range r.vols {
			if fresh[v.name] {
				v.state = restoreDeleted
			}
		}
		r.testExit("deleted")
	}
	if err := r.wait("each volume's present copy to be set aside", r.asideAll); err != nil {
		return stop(err)
	}
	// 3. Each volume declared again from its backup, and the mounts put back.
	changes = nil
	for _, v := range r.vols {
		if v.state != restoreDeleted {
			continue
		}
		f := ofields(v.old)
		f["from_backup"], _ = json.Marshal(v.pick.id)
		changes = append(changes, admission.Change{Op: "put", Kind: "volume", Name: v.name, Fields: f})
	}
	if len(changes) > 0 {
		for _, w := range r.ws {
			o, err := r.c.Object(r.cx, r.t, "workload", w.name)
			if err != nil {
				return stop(err)
			}
			ms := w.mounts
			put, err := r.workloadPut(o, &ms, restoreHold)
			if err != nil {
				return stop(err)
			}
			changes = append(changes, put)
		}
		at, err := r.apply("the volumes declared again", changes)
		if under(err) {
			return r.follow(depth, wrote, err.Error())
		}
		if err != nil {
			return stop(err)
		}
		if at.IsZero() {
			fmt.Fprintf(Out, "declared again already, by another run of this restore, from the same backups: nothing to write: %s\n", r.volNames(restoreDeleted))
		} else {
			wrote = true
			fmt.Fprintf(Out, "declared again at index %s, each from its backup: %s\n", at, r.volNames(restoreDeleted))
		}
		r.testExit("declared")
	}
	for _, v := range r.vols {
		o, err := r.c.Object(r.cx, r.t, "volume", v.name)
		if err != nil {
			return stop(err)
		}
		v.cur = o
	}
	// 4. Each made from its backup.
	if err := r.wait("each volume to be made from its backup", r.madeAll); err != nil {
		return stop(err)
	}
	for _, v := range r.vols {
		fmt.Fprintf(Out, "made: volume %s (%s) from backup %s, taken %s\n", v.name, v.cur.ID, v.pick.id, v.pick.at)
	}
	// 5. The lift.
	changes = nil
	for _, w := range r.ws {
		o, err := r.c.Object(r.cx, r.t, "workload", w.name)
		if err != nil {
			return stop(err)
		}
		put, err := r.workloadPut(o, nil, "none")
		if err != nil {
			return stop(err)
		}
		changes = append(changes, put)
	}
	if len(changes) > 0 {
		at, err := r.apply("the lift", changes)
		if err != nil {
			return stop(err)
		}
		if at.IsZero() {
			fmt.Fprintf(Out, "lifted already, by another run of this restore: nothing to write: %s\n", r.names())
		} else {
			fmt.Fprintf(Out, "lifted at index %s: %s\n", at, r.names())
		}
	}
	fmt.Fprintf(Out, "restored in %s:\n", r.t)
	for _, v := range r.vols {
		node := v.node
		if node == "" {
			node = "(none)"
		}
		fmt.Fprintf(Out, "  %s: made from backup %s, taken %s. The copy that was there (volume %s) is set aside on node %s as logical volume %s, in the node's volume group\n",
			v.name, v.pick.id, v.pick.at, v.old.ID, node, fmt.Sprintf(restoreAsideFmt, v.old.ID))
	}
	fmt.Fprintln(Out, "  nothing removes a copy set aside by itself: it is kept until a person removes it on its node, and keeps its room in the node's volume group until then. On its node, as root, `nextgen volume aside list` lists the copies there with their room, and `nextgen volume aside remove NAME` removes one")
	for _, w := range r.ws {
		fmt.Fprintf(Out, "  workload %s: the hold is lifted, and it starts again on node %s\n", w.name, w.node)
	}
	return ExitOK
}

// moved says how a volume this run is about to delete is no longer the one it read, or "" when
// each still is: another run deleted it, or deleted it and declared it again.
func (r *volRestore) moved(fresh map[string]bool) (string, error) {
	for _, v := range r.vols {
		if !fresh[v.name] {
			continue
		}
		o, err := r.c.Object(r.cx, r.t, "volume", v.name)
		var se *api.StatusError
		if errors.As(err, &se) && se.Code == 404 {
			return fmt.Sprintf("volume %s is no longer live: it was deleted after this run read it", v.name), nil
		}
		if err != nil {
			return "", err
		}
		if o.ID != v.old.ID {
			return fmt.Sprintf("volume %s was declared again at index %s, after this run read it", v.name, o.Index), nil
		}
	}
	return "", nil
}

// follow is a run whose step met a store changed after the run read it, as another run of
// nextgen volume restore of these volumes changes it (one restore at a time). It reads the store
// again. When the restore under way chose another backup, this run is refused and writes nothing
// more. When it is this same restore, to the same backups, this run goes on from where it stands,
// or ends when the other run has finished it. Otherwise it stops as any refused step does.
func (r *volRestore) follow(depth int, wrote bool, why string) int {
	fmt.Fprintf(Out, "the store changed after this run read it: %s\n", why)
	r2 := &volRestore{c: r.c, cx: r.cx, t: r.t, timeout: r.timeout, only: r.only}
	err := r2.read(r.named, r.from)
	var no refusal
	if errors.As(err, &no) {
		fmt.Fprintf(Err, "volume restore: refused: %s\n", no.msg)
		if wrote {
			fmt.Fprintln(Err, "the workloads stay held; this run writes nothing more")
		} else {
			fmt.Fprintln(Err, "nothing was written by this run")
		}
		return ExitRejected
	}
	if err != nil {
		return fail(fmt.Errorf("volume restore: %w", err))
	}
	under, done := 0, 0
	for i, v := range r2.vols {
		switch {
		case v.state != restoreFresh:
			under++
		case v.old.ID != r.vols[i].old.ID && ostr(v.old, "from_backup") == v.pick.id:
			done++ // a new identity made from this run's backup, its workloads no longer held
		}
	}
	switch {
	case done == len(r2.vols):
		fmt.Fprintf(Out, "another run of this restore, to the same backups, finished it; this run has nothing more to write:\n")
		for _, v := range r2.vols {
			fmt.Fprintf(Out, "  %s: volume %s, made from backup %s, taken %s, declared at index %s\n", v.name, v.old.ID, v.pick.id, v.pick.at, v.old.Index)
		}
		return ExitOK
	case under+done == len(r2.vols) && under > 0:
		fmt.Fprintln(Out, "another run of this restore, to the same backups, is under way: this run goes on from where the store stands")
		return r2.runFrom(depth+1, wrote)
	}
	fmt.Fprintf(Err, "volume restore: refused: %s\n", why)
	if wrote {
		fmt.Fprintln(Err, "nothing is lost: the workloads stay held, and the same command run again finishes this restore")
	} else {
		fmt.Fprintln(Err, "nothing was written by this run")
	}
	return ExitRejected
}

// stopped: every held workload's instance is held (its execution stopped) or done, or it has none.
func (r *volRestore) stopped() (bool, string, error) {
	insts, err := r.c.Objects(r.cx, r.t, "instance")
	if err != nil {
		return false, "", err
	}
	ws, err := r.c.Objects(r.cx, r.t, "workload")
	if err != nil {
		return false, "", err
	}
	for _, w := range r.ws {
		for _, o := range ws {
			if o.Name != w.name || o.State != "live" || !isHeld(o) {
				continue
			}
			for _, in := range insts {
				if ostr(in, "workload") == o.ID.String() {
					if s := ostr(in, "state"); s != "held" && s != "done" {
						return false, fmt.Sprintf("instance %s is %s", in.Name, s), nil
					}
				}
			}
		}
	}
	return true, "", nil
}

// asideAll: every volume being replaced is retired: its node set it aside, or was removed.
func (r *volRestore) asideAll() (bool, string, error) {
	for _, v := range r.vols {
		if v.state != restoreDeleted {
			continue
		}
		o, err := r.c.ObjectByID(r.cx, v.old.ID.String(), "")
		if err != nil {
			return false, "", err
		}
		if o.State != "retired" {
			return false, fmt.Sprintf("volume %s (%s) is %s: node %s has not reported it set aside", v.name, v.old.ID, o.State, v.node), nil
		}
	}
	return true, "", nil
}

// madeAll: every volume declared again is made from the backup chosen, by its record.
func (r *volRestore) madeAll() (bool, string, error) {
	recs, err := r.c.Objects(r.cx, r.t, "volume_backup")
	if err != nil {
		return false, "", err
	}
	for _, v := range r.vols {
		var rec api.Object
		for _, o := range recs {
			if ostr(o, "volume") == v.cur.ID.String() && o.State == "live" {
				rec = o
			}
		}
		if ostr(rec, "made_from") != v.pick.id {
			why := fmt.Sprintf("volume %s (%s) is not made from backup %s yet", v.name, v.cur.ID, v.pick.id)
			e := ostr(rec, "last_error")
			switch {
			case roomWords(e):
				// The node's restore run failed for room (internal/agent/agent/volumes.go,
				// noRoomError), and controller:backups took its words into the record.
				node := v.node
				if node == "" {
					node = "(its node)"
				}
				why = fmt.Sprintf("node %s %s %s (%s) from backup %s. The node said: %s. "+
					"To free room, on node %s as root: `nextgen volume aside list` lists the copies set aside there with the room each takes, and `nextgen volume aside remove NAME` removes one; "+
					"this restore goes on by itself once there is room, the workloads held until then",
					node, roomMark, v.name, v.cur.ID, v.pick.id, e, node)
			case e != "":
				why += ": " + e
			}
			return false, why, nil
		}
	}
	return true, "", nil
}

// roomMark is in the wait's line for a volume its node has no room to make (madeAll).
const roomMark = "has no room to make volume"

// roomWords says whether a node's words for a volume it did not make are a lack of room: the
// agent's own check before it makes a volume, or lvcreate's refusal (internal/agent/agent/
// volumes.go, noRoom).
func roomWords(e string) bool {
	return strings.Contains(e, "no room to make it") || strings.Contains(e, "insufficient free space")
}

// wait polls done until it is true, printing what it waits for every 30 s, up to --timeout. A
// node with no room to make a volume is said at once, and again only when its words change.
func (r *volRestore) wait(what string, done func() (bool, string, error)) error {
	end, said := time.Now().Add(r.timeout), time.Now()
	room := ""
	for {
		ok, now, err := done()
		if err != nil || ok {
			return err
		}
		if time.Now().After(end) {
			return waitEnded{fmt.Sprintf("waited %s for %s: %s", r.timeout, what, now)}
		}
		switch {
		case strings.Contains(now, roomMark):
			if now != room {
				fmt.Fprintf(Out, "  waiting for %s: %s\n", what, now)
				room, said = now, time.Now()
			}
		case time.Since(said) >= 30*time.Second:
			fmt.Fprintf(Out, "  waiting for %s: %s\n", what, now)
			said = time.Now()
		}
		select {
		case <-r.cx.Done():
			return errors.New("interrupted")
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func (r *volRestore) apply(what string, changes []admission.Change) (rev.Index, error) {
	cs := admission.Changeset{Changes: changes}
	res, err := r.c.Apply(r.cx, admission.ApplyRequest{Tenant: r.t, RequestID: ident.New(), Changeset: &cs})
	if err != nil {
		var se *api.StatusError
		if errors.As(err, &se) && len(se.Rejections) > 0 {
			var lines, codes []string
			for _, rj := range se.Rejections {
				lines = append(lines, rj.String())
				codes = append(codes, rj.Code)
			}
			return rev.Index{}, refusal{msg: fmt.Sprintf("%s: %s", what, strings.Join(lines, "; ")), codes: codes}
		}
		return rev.Index{}, fmt.Errorf("%s: %w", what, err)
	}
	return res.Index, nil
}

// testExit ends the command at once after the step named by NEXTGEN_TEST_RESTORE_EXIT, as a
// kill there would, when the test hooks are on (scripts/one-application.sh, R.6).
func (r *volRestore) testExit(step string) {
	if os.Getenv("NEXTGEN_TEST_HOOKS") == "1" && os.Getenv("NEXTGEN_TEST_RESTORE_EXIT") == step {
		fmt.Fprintf(Out, "test hook: the command ends here, after %s, as if killed\n", step)
		os.Exit(9)
	}
}

func (r *volRestore) names() string {
	var n []string
	for _, w := range r.ws {
		n = append(n, w.name)
	}
	return strings.Join(n, ", ")
}

func (r *volRestore) volNamesAll() string {
	var n []string
	for _, v := range r.vols {
		n = append(n, v.name)
	}
	return strings.Join(n, ", ")
}

func (r *volRestore) volNames(state string) string {
	var n []string
	for _, v := range r.vols {
		if v.state == state {
			n = append(n, v.name)
		}
	}
	return strings.Join(n, ", ")
}

// workloadPut is a put of the workload as stored, with its hold set and, when mounts is not
// nil, its mounts replaced. A put is a whole declaration, so every field is given, and given
// as a person may give it: the declared files as declaredFiles gives them, since admission
// refuses a file's content and size from anyone but the turn (P0409). Every other field of a
// workload is a person's, or recorded by the store and accepted when it is what the store
// recorded (secret_versions, P0505), as it is here.
func (r *volRestore) workloadPut(o api.Object, mounts *[]rmount, hold string) (admission.Change, error) {
	f := ofields(o)
	if raw, ok := f["files"]; ok {
		files, err := r.declaredFiles(o.Name, raw)
		if err != nil {
			return admission.Change{}, err
		}
		f["files"] = files
	}
	f["hold"], _ = json.Marshal(hold)
	if mounts != nil {
		ms := *mounts
		if ms == nil {
			ms = []rmount{}
		}
		f["mounts"], _ = json.Marshal(ms)
	}
	return admission.Change{Op: "put", Kind: "workload", Name: o.Name, Fields: f}, nil
}

// declaredFiles is a workload's files, as stored, in the form a person declares them. The turn
// stores each file (release 11) as its path, mode and user, a reference to the tenant's
// file_content named by the bytes' SHA-256, and the bytes' size; a person gives the bytes as
// text or base64 and never the content or size. So each stored file is given its content's
// bytes, as base64 when the content holds base64 and else as text, read from that file_content,
// with its path, mode and user as they are, and its content and size left out. The turn stores
// the same bytes under the same name again (admission/files.go, storeFiles), so the files are
// what they were, by digest. The bytes are checked against the name and the size first, so a
// put never declares bytes other than those the file referred to; a file that fails the check
// stops the restore before the change is sent. A file stored inline since release 10 holds
// its text or base64 and is given as it is.
func (r *volRestore) declaredFiles(workload string, raw json.RawMessage) (json.RawMessage, error) {
	if len(raw) == 0 || string(raw) == "null" {
		return raw, nil
	}
	var fs []map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fs); err != nil {
		return nil, fmt.Errorf("workload %s: its files do not read as a list of records: %w", workload, err)
	}
	for i, x := range fs {
		name := refName(x["content"])
		if name == "" {
			continue // inline since release 10: its text or base64, as it is
		}
		text, b64, err := r.storedContent(name)
		if err != nil {
			return nil, fmt.Errorf("workload %s: files[%d]: %w", workload, i, err)
		}
		var size int64
		if s := x["size"]; len(s) > 0 && string(s) != "null" {
			if json.Unmarshal(s, &size) != nil {
				return nil, fmt.Errorf("workload %s: files[%d]: its size %s is not a number", workload, i, s)
			}
			if b, _ := contentBytes(text, b64); int64(len(b)) != size {
				return nil, fmt.Errorf("workload %s: files[%d]: its size is %d, and its content %s holds %d bytes", workload, i, size, name, len(b))
			}
		}
		delete(x, "content")
		delete(x, "size")
		delete(x, "text")
		delete(x, "base64")
		if b64 != "" {
			x["base64"], _ = json.Marshal(b64)
		} else {
			x["text"], _ = json.Marshal(text)
		}
	}
	b, err := json.Marshal(fs)
	if err != nil {
		return nil, err
	}
	return b, nil
}

// storedContent is the tenant's file_content named name: its text and its base64, one of them
// set (both empty for a file of no bytes). Its bytes must hash to the name. Each is read once
// per run.
func (r *volRestore) storedContent(name string) (text, b64 string, err error) {
	if c, ok := r.contents[name]; ok {
		return c[0], c[1], nil
	}
	o, err := r.c.Object(r.cx, r.t, "file_content", name)
	if err != nil {
		return "", "", fmt.Errorf("its content %s: %w", name, err)
	}
	text, b64 = ostr(o, "text"), ostr(o, "base64")
	b, err := contentBytes(text, b64)
	if err != nil {
		return "", "", fmt.Errorf("its content %s: %w", name, err)
	}
	if got, _ := view.ContentName(b); got != name {
		return "", "", fmt.Errorf("its content %s holds bytes whose SHA-256 names %s: nothing is declared from it", name, got)
	}
	if r.contents == nil {
		r.contents = map[string][2]string{}
	}
	r.contents[name] = [2]string{text, b64}
	return text, b64, nil
}

// contentBytes is a file_content's bytes: its base64 decoded when it holds base64, else its
// text, as view.ContentBytes reads them in the server.
func contentBytes(text, b64 string) ([]byte, error) {
	if b64 == "" {
		return []byte(text), nil
	}
	b, err := base64.StdEncoding.Strict().DecodeString(b64)
	if err != nil {
		return nil, fmt.Errorf("base64 does not decode: %w", err)
	}
	return b, nil
}

// refName is a reference's name: a name, or {"name": ...}; "" when it is absent or null.
func refName(raw json.RawMessage) string {
	if len(raw) == 0 || string(raw) == "null" {
		return ""
	}
	var name string
	if json.Unmarshal(raw, &name) == nil {
		return name
	}
	var ref struct {
		Name string `json:"name"`
	}
	json.Unmarshal(raw, &ref)
	return ref.Name
}

// parseRestoreFrom reads --from: a span before now, a time, or else a backup's identifier.
func parseRestoreFrom(s string, now time.Time) (time.Time, string, bool) {
	if d, err := time.ParseDuration(s); err == nil && d > 0 {
		return now.Add(-d), "", true
	}
	if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
		return t, "", true
	}
	for _, layout := range []string{"2006-01-02 15:04:05", "2006-01-02 15:04", "2006-01-02T15:04:05", "2006-01-02T15:04"} {
		if t, err := time.ParseInLocation(layout, s, time.Local); err == nil {
			return t, "", true
		}
	}
	if len(s) >= 8 && strings.Trim(strings.ToLower(s), "0123456789abcdef") == "" {
		return time.Time{}, strings.ToLower(s), true
	}
	return time.Time{}, "", false
}

func isHeld(w api.Object) bool { h := ostr(w, "hold"); return h != "" && h != "none" }

func ofields(o api.Object) map[string]json.RawMessage {
	f := map[string]json.RawMessage{}
	for _, x := range o.Fields {
		f[x.Name] = x.Value
	}
	return f
}

func ostr(o api.Object, name string) string {
	for _, x := range o.Fields {
		if x.Name == name {
			var s string
			if json.Unmarshal(x.Value, &s) == nil {
				return s
			}
		}
	}
	return ""
}

func oint(o api.Object, name string) int64 {
	for _, x := range o.Fields {
		if x.Name == name {
			var n int64
			if json.Unmarshal(x.Value, &n) == nil {
				return n
			}
		}
	}
	return 0
}

// osecrets reads the secrets a workload runs, each with the version it runs from secret_versions
// (0 when none is recorded); a secret is a name, or {"name": ...}.
func osecrets(o api.Object) map[string]int64 {
	var refs []struct {
		Secret json.RawMessage `json:"secret"`
	}
	vers := map[string]int64{}
	for _, x := range o.Fields {
		switch x.Name {
		case "secrets":
			json.Unmarshal(x.Value, &refs)
		case "secret_versions":
			json.Unmarshal(x.Value, &vers)
		}
	}
	out := map[string]int64{}
	for _, s := range refs {
		var name string
		if json.Unmarshal(s.Secret, &name) != nil {
			var ref struct {
				Name string `json:"name"`
			}
			json.Unmarshal(s.Secret, &ref)
			name = ref.Name
		}
		if name != "" {
			out[name] = vers[name]
		}
	}
	return out
}

// omounts reads a workload's mounts; a mount's volume is a name, or {"name": ...}.
func omounts(o api.Object) []rmount {
	var raw []struct {
		Volume json.RawMessage `json:"volume"`
		Path   string          `json:"path"`
	}
	for _, x := range o.Fields {
		if x.Name == "mounts" {
			json.Unmarshal(x.Value, &raw)
		}
	}
	var out []rmount
	for _, m := range raw {
		var name string
		if json.Unmarshal(m.Volume, &name) != nil {
			var ref struct {
				Name string `json:"name"`
			}
			json.Unmarshal(m.Volume, &ref)
			name = ref.Name
		}
		out = append(out, rmount{Volume: name, Path: m.Path})
	}
	return out
}
