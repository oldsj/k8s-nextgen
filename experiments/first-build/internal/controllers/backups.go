package controllers

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// controller:backups (plans/lose-the-machine.md, L1). It runs on the runtime, for one volume or
// for the backup target at a time.
//
// A volume. Its volume_backup decision is the step record: the newest good backup (its
// identifier at the target, when it was taken, the bytes the run added there), how many backups
// the target lists, the run ordered and when, failures in a row and the last line, and due_ms,
// the wall time the newest good backup's next run is owed: one period after it, or for a volume
// with none, the time it was first found due.
//
//   - Due. A volume that is on, while there is a target and the volume is fixed on a node, is
//     ordered a run at due_ms, or at once if it has no record. The run's identifier goes into
//     the record, and the session sends the order in the node's next Assign while the record
//     names it. One run at a time: none is ordered while one is.
//   - Not made, or held (release 11). No run is ordered, and none is counted failed, until the
//     node reports the volume made (its volume_node's contents existing), nor while every
//     workload that mounts it is held, a retiring one counted with its hold. A run in flight
//     then is withdrawn with no failure. An order is made on condition that every workload
//     that mounts the volume is still at the revision read (admission.Unchanged), so one read
//     before a hold is refused if it would commit after it, and decided again.
//   - Mounted by none (release 11). No run is ordered, and R0307 does not open, while no
//     workload mounts the volume: nothing writes to it. A run in flight is left to end.
//   - Good. A run is good when its node reports it done with a backup the target lists. The
//     record takes it, the run ends, and due_ms moves to one period after it was taken.
//   - Failed. A run reported failed, reported done with nothing listed, or not ended within one
//     period of its order (the node silent, its agent too old to be sent the order, or the
//     credential unreadable) ends with one failure more and the line. The next run is ordered
//     a quarter of a period after the failed one's order, at most an hour, and not before
//     due_ms.
//   - R0307 opens when due_ms is one whole period past: a run was owed and no good backup came
//     in that period. It opens the same way whatever kept the backup from coming, and ends at
//     the next good backup.
//
// Every time is on the wall clock, not the running clock, so a control plane that was stopped
// does not hide a missed run: at its start R0307 is opened for every period that passed. No
// run is ordered and R0307 does not open while the control plane is held after `nextgen
// restore`; a volume with backup off, or with no target, is ordered nothing, its run ends and
// its R0307 ends.
//
// The backup target. R0901 opens on it by the same rule, against the store's own backup timer:
// the file backup.last beside the store, which the server reads now and then (evidence), names
// the newest good run of the store's own backup; R0901 opens when that is two of the timer's
// hours old, and ends when a newer one is read. A store whose timer has written no file is
// measured from the control plane's start.

// BackupOptions are controller:backups's test settings, given only with the test hooks.
type BackupOptions struct {
	// Period is every volume's period in place of its backup_every, which is at least one
	// minute. Zero reads backup_every.
	Period time.Duration
	// StoreHour is the store's backup timer's period in place of its hour. Zero is an hour.
	StoreHour time.Duration
}

// defaultBackupEvery is a volume's period when nothing says another: the seed's default for
// backup_every, one hour from release 13 (plans/release-13.md, decision 14), where it was 24.
const defaultBackupEvery = time.Hour

// storeBackupHour is the store's own backup timer's period (scripts/home-trial/nextgen-backup.timer).
const storeBackupHour = time.Hour

// backupKinds are the kinds controller:backups reads that view.Kinds does not hold. Each is
// zero in a store without it.
type backupKinds struct {
	target ident.ID      // backup_target's kind
	record kinds.KindRev // volume_backup, a decision kind read by name
}

func loadBackupKinds(v store.View, k view.Kinds) (backupKinds, error) {
	var bk backupKinds
	tk, err := v.Kind(k.Root, "backup_target")
	if err == nil {
		bk.target = tk.Kind
	} else if !errors.Is(err, store.ErrNotFound) {
		return bk, err
	}
	rk, err := v.Kind(k.Root, "volume_backup")
	if err == nil {
		bk.record = rk
	} else if !errors.Is(err, store.ErrNotFound) {
		return bk, err
	}
	return bk, nil
}

// The observation keys of the two backup observations.
const storeBackupKey = "store.backup"

func backupRunKey(vol ident.ID) string { return "b:" + vol.String() }

// askKey is the key of the asks of a backup now that name a volume (release 13, N).
func askKey(vol ident.ID) string { return "a:" + vol.String() }

// asked is every ask of a backup now that names the volume vol and has not lapsed (release 13,
// N; decision 10): an observation, held by the control plane in memory and never in the store.
// An ask that is taken invokes the controller again for each volume it names.
func (in *invocation) asked(vol ident.ID) []evidence.Ask {
	in.observe(evidence.ObsVolumeAsked, askKey(vol))
	if in.c.o.Evidence == nil {
		return nil
	}
	return in.c.o.Evidence.Asked(vol)
}

// backupRun is a volume's run as its node last reported it: one of the accessors through which
// a controller's function learns what a node says (runtime.go). What-if does not evaluate this
// controller, so no hypothesis is laid over it.
func (in *invocation) backupRun(node string, vol, run ident.ID) (nodeproto.BackupRun, bool) {
	in.observe(evidence.ObsVolumeBackup, backupRunKey(vol))
	if in.c.o.Evidence == nil {
		return nodeproto.BackupRun{}, false
	}
	return in.c.o.Evidence.BackupRun(node, run, vol)
}

// nodeProtocol is a node's protocol as its last session's Hello gave it (release 13, T1): below
// 17 a set is not ordered on it (decision 8). It is an observation: a session that opens or
// ends invokes the controller again. It is held in memory, not read from the store.
func (in *invocation) nodeProtocol(node string) (int, bool) {
	in.observe("node.session", "sessions")
	if in.c.o.Sessions == nil {
		return 0, false
	}
	return in.c.o.Sessions.Protocol(node)
}

// setPrefix begins the last line of a run of a set that failed, so the line says which run it
// was and a record shows it has taken that run's result (setTaken).
func setPrefix(run ident.ID) string { return "set run " + short(run.String()) + ": " }

// setTaken says whether the record rec holds its result of the set run run, as the node
// reported it: the backup it made, or a failure of that run.
func setTaken(rk kinds.KindRev, rec store.Object, rep nodeproto.BackupRun, ok bool, run ident.ID) bool {
	if ok && rep.State == "done" && rep.Backup != "" && view.Str(rk, rec, "newest") == clip(rep.Backup, 128) {
		return true
	}
	return strings.HasPrefix(view.Str(rk, rec, "last_error"), setPrefix(run))
}

// setOf is the set the node says a run's backup was taken in, or "" for one taken alone.
func setOf(rep nodeproto.BackupRun) string {
	if rep.Set == nil {
		return ""
	}
	return clip(*rep.Set, 36)
}

// storeBackup is what the server last read of the store's backup.last.
func (in *invocation) storeBackup() evidence.StoreBackup {
	in.observe(evidence.ObsStoreBackup, storeBackupKey)
	if in.c.o.Evidence == nil {
		return evidence.StoreBackup{}
	}
	return in.c.o.Evidence.StoreBackup()
}

// backupObjects is every object controller:backups acts on, for a read whose path is "all":
// every volume that is not retired, and the backup target.
func (c *Controllers) backupObjects(read func() (store.View, error)) ([]ident.ID, error) {
	v, err := read()
	if err != nil {
		return nil, err
	}
	own, err := c.ownObjects(v, func(store.Object) bool { return true })
	if err != nil {
		return nil, err
	}
	return own["backups"], nil
}

// backupPeriod is a volume's period: the test setting, or its backup_every.
func (c *Controllers) backupPeriod(kr kinds.KindRev, o store.Object) time.Duration {
	if c.o.Backups.Period > 0 {
		return c.o.Backups.Period
	}
	if ms := view.FInt(kr, o, kinds.VolumeBackupEvery); ms > 0 {
		return time.Duration(ms) * time.Millisecond
	}
	return defaultBackupEvery
}

// storeHour is the store's backup timer's period: the test setting, or an hour.
func (c *Controllers) storeHour() time.Duration {
	if c.o.Backups.StoreHour > 0 {
		return c.o.Backups.StoreHour
	}
	return storeBackupHour
}

// retryAfter is how long after a failed run's order the next is ordered: a quarter of the
// period, at most an hour.
func retryAfter(p time.Duration) time.Duration { return min(p/4, time.Hour) }

// reconcileBackup is controller:backups for one object.
func (c *Controllers) reconcileBackup(in *invocation) error {
	switch {
	case in.o.Kind == c.k.Volume.Kind:
		return c.backupVolume(in)
	case !c.bk.target.IsZero() && in.o.Kind == c.bk.target:
		return c.backupStore(in)
	}
	return in.nothing("controller:backups acts on volumes and the backup target only")
}

// backupVolume is controller:backups for one volume.
func (c *Controllers) backupVolume(in *invocation) error {
	k, v, o, rk := c.k, in.v, in.o, c.bk.record
	vkr, err := c.kindRev(v, o.KindRev)
	if err != nil {
		return err
	}
	t, err := v.TenantByID(o.Tenant)
	if err != nil {
		return err
	}
	name := strings.TrimPrefix(t.Path+"/", kinds.RootTenant+"/") + o.Name
	rec, hasRec, err := view.VolumeBackupRecord(v, rk.Kind, o.ID)
	if err != nil {
		return err
	}
	stale, isOpen, err := view.OpenDiagnosisOf(v, k, o.ID, "R0307")
	if err != nil {
		return err
	}
	other, otherOpen, err := view.OpenDiagnosisOf(v, k, o.ID, "R0308")
	if err != nil {
		return err
	}
	runID := ""
	if hasRec {
		runID = view.Str(rk, rec, "run")
	}

	// stop ends the ordered run, R0307 and R0308: the volume is deleted, its backup is off, or
	// there is no target.
	stop := func(why, endReason string) error {
		d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID}
		var ends []string
		if isOpen {
			d.Rows = append(d.Rows, endDiagnosis(stale, endReason))
			ends = append(ends, "R0307 ends")
		}
		if otherOpen {
			d.Rows = append(d.Rows, endDiagnosis(other, endReason))
			ends = append(ends, "R0308 ends")
		}
		if runID != "" {
			d.Rows = append(d.Rows, admission.DecisionRow{Op: "update", Kind: "volume_backup", ID: rec.ID, Prev: rec.Rev,
				Fields: map[string]json.RawMessage{"run": raw("")}})
			ends = append(ends, "run "+short(runID)+" ends")
		}
		if len(d.Rows) == 0 {
			return in.nothing("volume %s: %s", name, why)
		}
		d.Reason = clip(fmt.Sprintf("volume %s: %s; %s", name, why, strings.Join(ends, "; ")), admission.MaxReason)
		return in.decide(d)
	}
	if o.State != store.Live {
		return stop("deleted, so it is backed up no more", "retired")
	}
	if view.FStr(vkr, o, kinds.VolumeBackup) == "off" {
		return stop("its backup is off, so no backup is ordered", "lifted")
	}
	target, hasTarget, err := view.ReadBackupTarget(v, k, c.bk.target)
	if err != nil {
		return err
	}
	if !hasTarget {
		return stop("there is no backup target, so no backup is ordered", "lifted")
	}
	// The asks of a backup now are read before anything else is waited for, so that every
	// invocation that may order a run is invoked again by an ask (release 13, N).
	asks := in.asked(o.ID)
	node, contents := "", ""
	if vn, ok, err := view.VolumeNodeRecord(v, k, o.ID); err != nil {
		return err
	} else if ok && view.Str(k.VolumeNode, vn, "state") == "fixed" {
		node, contents = view.Str(k.VolumeNode, vn, "node"), view.Str(k.VolumeNode, vn, "contents")
	}
	if node == "" {
		return in.waitRead("volume_node", kinds.FieldState, "until volume %s is fixed on a node: a volume is backed up once a node holds it", name)
	}
	// The hold is logged once, by an invocation and not by an evaluation for explain.
	if held, _ := restore.Held(); held && (in.dry != nil || c.held("backups")) {
		return in.waitLive("until a person says this control plane is the live one: it was restored from a backup, and until then no backup is ordered and R0307 does not open")
	}

	p := c.backupPeriod(vkr, o)
	// A backup set (release 13, T1; plans/release-13.md, decisions 1, 5, 6 and 8). On a node at
	// protocol 17 or above, a volume whose set has more than one member is backed up at the
	// shortest period among them. The set's part on the node that may be backed up now has a
	// lead (view.FindSetPart): it alone orders, one run for the part, and keeps it until each
	// member has taken its result or one period passes; each other member orders nothing and
	// takes its own result from the lead's run. A volume that may not be backed up now, one with
	// a run of its own in flight, and every volume on a node below 17, is decided alone, as
	// release 12 decided it.
	//
	// A node with no session since this control plane started (unheard) has no protocol known
	// yet, and the protocol decides between one run for the set and one for each member. So a
	// volume whose set has more than one member orders no run, alone or as a set, until the
	// node's session opens; the session's opening invokes the controller again (nodeProtocol's
	// observation), and it then decides as above. Meanwhile it is taken at the set's period, as
	// before the restart, and everything else goes on: a run in flight is taken or fails, a hold
	// withdraws it, and R0307 opens by its rule. A volume in no set is not changed.
	var set view.BackupSet
	var part view.SetPart
	lead, member, unheard := false, false, false
	if proto, known := in.nodeProtocol(node); !known || proto >= nodeproto.SetSince {
		if set, err = view.FindBackupSet(v, k, o); err != nil {
			return err
		}
		if set.Joined() {
			for _, m := range set.Members {
				p = min(p, c.backupPeriod(m.Kind, m.Volume))
			}
			unheard = !known
		}
		if set.Joined() && known {
			if part, err = view.FindSetPart(v, k, rk, set, node, k.Root.String(), target); err != nil {
				return err
			}
			if part.Joined() {
				lead = part.Lead.Volume.ID == o.ID
				member = !lead && slices.ContainsFunc(part.Members, func(m view.SetMember) bool { return m.Volume.ID == o.ID })
			}
			if lead { // the lead orders for every member of its run, so their asks are its own
				for _, m := range part.Members {
					if m.Volume.ID != o.ID {
						asks = append(asks, in.asked(m.Volume.ID)...)
					}
				}
			}
		}
	}
	now := in.wallNow()
	var newestAt, runAt time.Time
	var failures, dueMs int64
	lastErr := ""
	if hasRec {
		newestAt = parseTime(view.Str(rk, rec, "newest_at"))
		runAt = parseTime(view.Str(rk, rec, "run_at"))
		failures = view.Int(rk, rec, "failures")
		lastErr = view.Str(rk, rec, "last_error")
		dueMs = view.Int(rk, rec, "due_ms")
	}
	// An ask of a backup now that the control plane took after this volume's last order makes a
	// run owed now (release 13, N; decisions 10 and 12). A run in flight was ordered before it,
	// so a second follows that one. The asks of a member of the lead's run count as the lead's.
	var askers []string
	for _, a := range asks {
		if a.At.After(runAt) && !slices.Contains(askers, a.By) {
			askers = append(askers, a.By)
		}
	}
	// due is the wall time the newest good backup's next run is owed.
	var due time.Time
	switch {
	case !newestAt.IsZero():
		due = newestAt.Add(p)
	case dueMs > 0:
		due = time.UnixMilli(dueMs)
	default:
		due = now
	}

	fields := map[string]json.RawMessage{}
	var said []string
	good, owedUnheard := false, false
	var waits []time.Time
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID}

	// 0. A volume made from a backup (L6). Its restore run is the volume's identity. Until its
	// node reports it made, no run is ordered and R0307 does not open; when it does, the record
	// takes which backup it was made from, when that was taken and which store wrote it.
	self, continues := k.Root.String(), target.Continues
	var madeFrom, madeFromAt, madeFromStore, making string
	if hasRec {
		madeFrom, madeFromAt, madeFromStore = view.Str(rk, rec, "made_from"), view.Str(rk, rec, "made_from_at"), view.Str(rk, rec, "made_from_store")
	}
	if from := view.FStr(vkr, o, kinds.VolumeFromBackup); from != "" {
		rep, ok := in.backupRun(node, o.ID, o.ID)
		ok = ok && rep.Order == "restore"
		switch {
		case ok && rep.State == "done":
			if b, at, st := clip(rep.Backup, 128), clip(rep.TakenAt, 40), clip(rep.Store, 36); b != madeFrom || at != madeFromAt || st != madeFromStore {
				madeFrom, madeFromAt, madeFromStore = b, at, st
				fields["made_from"], fields["made_from_at"], fields["made_from_store"] = raw(b), raw(at), raw(st)
				said = append(said, fmt.Sprintf("made from backup %s, taken %s by store %s", clip(b, 64), at, orNone(st)))
			}
		case ok && rep.State == "failed":
			making = fmt.Sprintf("node %s has not made it from backup %s: %s", node, from, clip(strings.TrimSpace(rep.Error), 200))
			if e := clip(strings.TrimSpace(rep.Error), 1024); e != lastErr {
				lastErr = e
				fields["last_error"] = raw(e)
				said = append(said, "the restore failed: "+clip(e, 200))
			}
		case ok:
			making = fmt.Sprintf("node %s is making it from backup %s", node, from)
		case madeFrom == "":
			making = fmt.Sprintf("node %s has not yet reported it made from backup %s", node, from)
		}
	}

	// One writer (L6). R0308 is open while the newest backup at the volume's repository is
	// another store's, one this store does not carry on from (the target's continues): a volume
	// made from such a backup, until this store has a good backup of its own, or a run the node
	// refused because the newest backup's tag named such a store. While it is open no run is
	// ordered, until the target changes after it opened: the next run then goes to the node,
	// whose own check of the tag decides. It ends at the next good backup.
	foreign := func(s string) bool { return s != "" && s != "none" && s != self && s != continues }
	blocked := ""
	switch {
	case otherOpen:
		if f := view.Facts(k, other); foreign(f["store"]) && target.Object.Index.Compare(other.Index) <= 0 {
			blocked = fmt.Sprintf("the newest backup at its repository was written by store %s, and this store does not carry on from it", f["store"])
		}
	case making == "" && foreign(madeFromStore) && newestAt.IsZero():
		d.Rows = append(d.Rows, otherWriterRow(vkr, o, name, madeFromStore, madeFromAt, &said))
		blocked = fmt.Sprintf("it was made from a backup store %s wrote, and this store does not carry on from it", madeFromStore)
	}

	// Not made, held, and mounted by none (release 11). Until the node reports the volume made
	// (controller:instances then writes its contents existing), there is nothing on the node to
	// back up: no run is ordered and none is counted failed. While every workload that mounts it
	// is held, a retiring one with the hold it has, its data may be half restored: no run is
	// ordered, so no backup of it is listed as good. A run in flight when either begins is
	// withdrawn with no failure counted; a node that already started it is not stopped, and its
	// report is not taken. While no workload mounts it, nothing writes to it: no run is ordered,
	// and one in flight is left to end.
	notMade, onHold, unmounted := "", "", ""
	if making == "" && contents != "existing" {
		notMade = fmt.Sprintf("node %s has not reported it made", node)
	}
	ms, err := c.mounters(v, o)
	if err != nil {
		return err
	}
	var names []string
	allHeld := len(ms) > 0
	for _, m := range ms {
		names = append(names, m.name)
		allHeld = allHeld && m.held
	}
	switch {
	case len(ms) == 0:
		unmounted = "no workload mounts it"
	case allHeld:
		onHold = fmt.Sprintf("every workload that mounts it is held (%s)", strings.Join(names, ", "))
	}
	if why := cmp.Or(onHold, notMade); why != "" && runID != "" {
		fields["run"] = raw("")
		said = append(said, fmt.Sprintf("run %s is withdrawn, and no failure is counted: %s", short(runID), why))
		runID = ""
	}

	// 1. The run in flight: good, failed, or not ended within one period. take reads the node's
	// report of a run ordered at runAt into this volume's record, and says whether it ended;
	// prefix begins the line of a failed run of a set.
	newestSet := ""
	if hasRec {
		newestSet = view.Str(rk, rec, "newest_set")
	}
	take := func(rep nodeproto.BackupRun, ok bool, runID string, runAt time.Time, prefix string) bool {
		fail := ""
		switch {
		case ok && rep.State == "done" && rep.Backup != "" && rep.Listed > 0:
			taken := parseTime(rep.TakenAt)
			if taken.IsZero() {
				taken = now
			}
			newestAt, failures, lastErr, good = taken, 0, "", true
			due = taken.Add(p)
			fields["newest"], fields["newest_at"], fields["newest_bytes"] = raw(clip(rep.Backup, 128)), raw(stamp(taken)), raw(max(rep.SizeBytes, 0))
			fields["listed"], fields["failures"], fields["last_error"] = raw(rep.Listed), raw(0), raw("")
			if s := setOf(rep); s != newestSet {
				newestSet, fields["newest_set"] = s, raw(s)
			}
			inSet := ""
			if s := setOf(rep); s != "" {
				inSet = " in set " + short(s)
			}
			said = append(said, fmt.Sprintf("run %s made backup %s%s, which the target lists", short(runID), clip(rep.Backup, 64), inSet))
		case ok && rep.State == "done":
			fail = fmt.Sprintf("node %s reported run %s done, and the target does not list its backup", node, short(runID))
		case ok && rep.State == "failed":
			fail = strings.TrimSpace(rep.Error)
			if fail == "" {
				fail = fmt.Sprintf("node %s reported run %s failed, with no line", node, short(runID))
			}
			// The node's tag check refused the run: its report names the store whose backup is
			// the newest at the repository. A new R0308 takes the place of an open one, so
			// the target's change it was let through on is behind it.
			if foreign(rep.Store) {
				if otherOpen {
					d.Rows = append(d.Rows, endDiagnosis(other, "lifted"))
					otherOpen = false
				}
				d.Rows = append(d.Rows, otherWriterRow(vkr, o, name, rep.Store, rep.TakenAt, &said))
				blocked = fmt.Sprintf("node %s found the newest backup at its repository written by store %s, and this store does not carry on from it", node, rep.Store)
			}
		case runAt.IsZero() || !now.Before(runAt.Add(p)):
			fail = fmt.Sprintf("node %s did not end run %s within one period, %s", node, short(runID), span(p))
			if ok && rep.State == "running" {
				fail = fmt.Sprintf("node %s reported run %s running for a whole period, %s", node, short(runID), span(p))
			}
		default:
			waits = append(waits, runAt.Add(p))
			return false
		}
		if fail != "" {
			failures++
			lastErr = clip(prefix+fail, 1024)
			fields["failures"], fields["last_error"] = raw(failures), raw(lastErr)
			said = append(said, fmt.Sprintf("run %s failed: %s", short(runID), clip(fail, 200)))
		}
		return true
	}
	switch {
	case lead && runID != "":
		// The lead of a set's run takes its own result once, and keeps the run, so the node
		// keeps every member's report, until each member it reported has taken its result, or
		// one period passes.
		run, _ := ident.Parse(runID)
		rep, ok := in.backupRun(node, o.ID, run)
		mine := hasRec && setTaken(rk, rec, rep, ok, run)
		if !mine {
			mine = take(rep, ok, runID, runAt, setPrefix(run))
		}
		var waiting []string
		for _, m := range part.Members {
			if m.Volume.ID == o.ID {
				continue
			}
			mrep, mok := in.backupRun(node, m.Volume.ID, run)
			if mok && (mrep.State == "running" || !setTaken(rk, part.Records[m.Volume.ID], mrep, mok, run)) {
				waiting = append(waiting, m.Volume.Name)
			}
		}
		switch {
		case mine && len(waiting) == 0, !runAt.IsZero() && !now.Before(runAt.Add(p)):
			runID = ""
			fields["run"] = raw("")
			said = append(said, fmt.Sprintf("set run %s ends", short(run.String())))
		case mine:
			waits = append(waits, runAt.Add(p))
			said = append(said, fmt.Sprintf("set run %s stays until %s take their results", short(run.String()), strings.Join(waiting, ", ")))
		}
	case member && !part.Run.IsZero():
		// A member takes its own result from the lead's run, once, with the lead's order time.
		leadAt := parseTime(view.Str(rk, part.Records[part.Lead.Volume.ID], "run_at"))
		rep, ok := in.backupRun(node, o.ID, part.Run)
		if !leadAt.IsZero() && !(hasRec && setTaken(rk, rec, rep, ok, part.Run)) && take(rep, ok, part.Run.String(), leadAt, setPrefix(part.Run)) {
			runAt = leadAt
			fields["run_at"] = raw(stamp(leadAt))
		}
	case runID != "":
		run, _ := ident.Parse(runID)
		rep, ok := in.backupRun(node, o.ID, run)
		if take(rep, ok, runID, runAt, "") {
			runID = ""
			fields["run"] = raw("")
		}
	}
	// While the volume is being made from a backup or is not yet made, while every workload that
	// mounts it is held, while no workload mounts it, or while R0308 holds its runs, nothing is
	// owed: its period starts again when that ends, from its newest good backup or, with none,
	// then.
	held := making != "" || notMade != "" || onHold != "" || blocked != "" || unmounted != ""
	switch {
	case held && dueMs != 0 && newestAt.IsZero():
		fields["due_ms"] = raw(0)
	case !held && due.UnixMilli() != dueMs:
		fields["due_ms"] = raw(due.UnixMilli())
	}
	if otherOpen && good {
		d.Rows = append(d.Rows, endDiagnosis(other, "ready"))
		said = append(said, "R0308 ends")
	}

	// 2. A run ordered when owed, one at a time. A member of a set's run orders nothing; the
	// lead orders when the first of the run's members is owed, and not before a quarter of a
	// period after a failed run of any of them. An ask of a backup now newer than the last
	// order makes the run owed at once (slice N). Nothing is ordered while held: while the
	// volume is being made from a backup or is not yet made, while every workload that mounts
	// it is held, while R0308 holds its runs, or while no workload mounts it. A member of a set
	// on a node unheard since the start orders nothing while owed, and says so.
	if runID == "" && !held && !member {
		next := due
		var retry time.Time
		if failures > 0 && !runAt.IsZero() {
			retry = runAt.Add(retryAfter(p))
		}
		if lead {
			for _, m := range part.Members {
				mrec, ok := part.Records[m.Volume.ID]
				if m.Volume.ID == o.ID {
					continue
				}
				md := now
				if ok {
					if na := parseTime(view.Str(rk, mrec, "newest_at")); !na.IsZero() {
						md = na.Add(p)
					} else if dm := view.Int(rk, mrec, "due_ms"); dm > 0 {
						md = time.UnixMilli(dm)
					}
					if ra := parseTime(view.Str(rk, mrec, "run_at")); view.Int(rk, mrec, "failures") > 0 && !ra.IsZero() && ra.Add(retryAfter(p)).After(retry) {
						retry = ra.Add(retryAfter(p))
					}
				}
				if md.Before(next) {
					next = md
				}
			}
		}
		if retry.After(next) {
			next = retry
		}
		if len(askers) > 0 {
			next = now
		}
		switch {
		case now.Before(next):
			waits = append(waits, next)
		case unheard:
			// Owed, and the node's protocol is not known: nothing is ordered until its session
			// opens, which invokes the controller again.
			owedUnheard = true
			said = append(said, fmt.Sprintf("a run is owed, and none is ordered, alone or as a set, until node %s opens a session: its protocol decides whether the set %s is backed up as one run", node, strings.Join(set.Names(), ", ")))
		default:
			run := ident.New()
			fields["run"], fields["run_at"] = raw(run.String()), raw(stamp(now))
			waits = append(waits, now.Add(p))
			if lead {
				// One run for the set's part on the node, on condition that no workload the set
				// joins has changed since this read: a hold set on any member's workload, a call
				// or a mount dropped, after it refuses the order (D0101).
				var names []string
				for _, m := range part.Members {
					names = append(names, m.Volume.Name)
				}
				said = append(said, fmt.Sprintf("orders set run %s on node %s, of volumes %s", short(run.String()), node, strings.Join(names, ", ")))
				for _, w := range set.Workloads {
					d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev})
				}
			} else {
				said = append(said, fmt.Sprintf("orders run %s on node %s", short(run.String()), node))
				// On condition that no workload that mounts the volume has changed since this
				// read: a hold set, a retire or a mount dropped after it refuses the order (D0101).
				for _, m := range ms {
					d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: m.id, Rev: m.rev})
				}
			}
			if len(askers) > 0 {
				said = append(said, "for a backup now asked by "+strings.Join(askers, ", "))
			}
		}
	}

	// 3. R0307: a run was owed and a whole period passed with no good backup.
	staleAt := due.Add(p)
	switch {
	case isOpen && good:
		d.Rows = append(d.Rows, endDiagnosis(stale, "ready"))
		said = append(said, "R0307 ends")
	case held:
	case !isOpen && !now.Before(staleAt):
		facts := map[string]string{"volume": name, "target": target.Address, "period": span(p)}
		if newestAt.IsZero() {
			facts["newest"], facts["age"] = "never", span(now.Sub(due))
		} else {
			facts["newest"], facts["age"] = stamp(newestAt.Truncate(time.Second)), span(now.Sub(newestAt))
		}
		if failures > 0 {
			facts["failures"] = strconv.FormatInt(failures, 10)
		}
		if lastErr != "" {
			facts["line"] = lastErr
		}
		line := "R0307"
		if decl, ok := vkr.Diagnosis("R0307"); ok {
			line = diag.Render(decl, facts).Line()
		}
		d.Rows = append(d.Rows, admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: ident.New(), Name: o.Name,
			Fields: map[string]json.RawMessage{"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw("R0307"),
				"state": raw("open"), "facts": raw(facts)}})
		said = append(said, "opens "+line)
	case !isOpen:
		waits = append(waits, staleAt)
	}

	if len(fields) > 0 {
		if hasRec {
			d.Rows = append([]admission.DecisionRow{{Op: "update", Kind: "volume_backup", ID: rec.ID, Prev: rec.Rev, Fields: fields}}, d.Rows...)
		} else {
			fields["volume"] = raw(o.ID.String())
			d.Rows = append([]admission.DecisionRow{{Op: "insert", Kind: "volume_backup", ID: ident.New(), Name: o.Name, Fields: fields}}, d.Rows...)
		}
	}
	// The earliest wall time something is owed: the run's period, the next order, R0307.
	var at time.Time
	for _, w := range waits {
		if w.After(now) && (at.IsZero() || w.Before(at)) {
			at = w
		}
	}
	waitFor := func() {
		switch {
		case making != "":
			in.waitObs(evidence.ObsVolumeBackup, "volume %s: %s; no backup is ordered and R0307 does not open until it is made", name, making)
		case notMade != "":
			in.waitRead("volume_node", "contents", "volume %s: %s; no backup is ordered, none is counted failed and R0307 does not open until it does", name, notMade)
		case onHold != "":
			in.waitRead("workload", "hold", "volume %s: %s; no backup is ordered and R0307 does not open until a hold is lifted", name, onHold)
			in.orRead("workload", "mounts")
		case blocked != "":
			in.waitRead("backup_target", "continues", "volume %s: %s; no backup is ordered until it does, or the target changes", name, blocked)
		case unmounted != "" && at.IsZero():
			in.waitRead("workload", "mounts", "volume %s: %s; no backup is ordered and R0307 does not open until a workload mounts it", name, unmounted)
		case unmounted != "":
			in.waitWall(at, "volume_backup", "due_ms", "field", fmt.Sprintf("volume %s: %s, so no run is ordered and R0307 does not open; the run in flight is counted failed at %s if it has not ended",
				name, unmounted, stamp(at.Truncate(time.Second))))
		case owedUnheard:
			in.waitObs("node.session", "volume %s: a run is owed, and node %s has had no session since this control plane started: no run is ordered, alone or as a set, until it opens one, since its protocol decides whether the set %s is backed up as one run",
				name, node, strings.Join(set.Names(), ", "))
			if !at.IsZero() {
				in.waitWall(at, "volume_backup", "due_ms", "field", fmt.Sprintf("volume %s: backed up every %s, and no run is ordered until node %s opens a session; R0307 opens if no good backup comes within a period of %s",
					name, span(p), node, stamp(due.Truncate(time.Second))))
			}
		case !at.IsZero():
			owed := "is owed"
			if !now.Before(due) {
				owed = "was owed"
			}
			in.waitWall(at, "volume_backup", "due_ms", "field", fmt.Sprintf("volume %s: backed up every %s; a run %s at %s, and R0307 opens if no good backup comes within a period of that",
				name, span(p), owed, stamp(due.Truncate(time.Second))))
		}
	}
	if len(d.Rows) == 0 {
		waitFor()
		return nil
	}
	d.Reason = clip(fmt.Sprintf("volume %s: %s", name, strings.Join(said, "; ")), admission.MaxReason)
	if err := in.decide(d); err != nil {
		return err
	}
	// The decision changes the record, which invokes the controller again, and that invocation
	// registers what is owed next. It is registered here too, so the volume is never without it.
	waitFor()
	return nil
}

// mounter is a workload that mounts a volume, as controller:backups read it.
type mounter struct {
	id   ident.ID
	name string // with "(retiring)" after it for one that is
	rev  rev.Revision
	held bool
}

// mounters lists the workloads that mount the volume o: the live ones and the retiring ones,
// which keep their mounts and their hold until their tombstone. Each comes with the revision
// read, so that an order of a run can be made on condition that none has changed since.
func (c *Controllers) mounters(v store.View, o store.Object) ([]mounter, error) {
	refs, err := v.Referrers(o.ID)
	if err != nil {
		return nil, err
	}
	var out []mounter
	seen := map[ident.ID]bool{}
	for _, ref := range refs {
		w := ref.From
		if w.State == store.Retired || seen[w.ID] {
			continue
		}
		wkr, err := c.kindRev(v, w.KindRev)
		if errors.Is(err, store.ErrNotFound) {
			continue
		} else if err != nil {
			return nil, err
		}
		if wkr.Name != "workload" {
			continue
		}
		if n, _ := kinds.RefFieldName(wkr, ref.Field); n != "mounts" && !strings.HasPrefix(n, "mounts.") {
			continue
		}
		seen[w.ID] = true
		m := mounter{id: w.ID, name: w.Name, rev: w.Rev}
		if w.State == store.Retiring {
			m.name += " (retiring)"
		}
		h := view.FStr(wkr, w, kinds.WorkloadHold)
		m.held = h != "" && h != "none"
		out = append(out, m)
	}
	return out, nil
}

// otherWriterRow opens R0308 on the volume o: store writer wrote the newest backup at its
// repository, taken at newest, and this store does not carry on from it.
func otherWriterRow(vkr kinds.KindRev, o store.Object, name, writer, newest string, said *[]string) admission.DecisionRow {
	if newest == "" {
		newest = "an unknown time"
	}
	facts := map[string]string{"volume": name, "store": writer, "newest": newest}
	line := "R0308"
	if decl, ok := vkr.Diagnosis("R0308"); ok {
		line = diag.Render(decl, facts).Line()
	}
	*said = append(*said, "opens "+line)
	return admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: ident.New(), Name: o.Name,
		Fields: map[string]json.RawMessage{"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw("R0308"),
			"state": raw("open"), "facts": raw(facts)}}
}

// orNone is a store's identity for a line, or none.
func orNone(s string) string {
	if s == "" {
		return "none"
	}
	return s
}

// backupStore is controller:backups for the backup target: R0901 from the store's own backup.
func (c *Controllers) backupStore(in *invocation) error {
	k, v, o := c.k, in.v, in.o
	open, isOpen, err := view.OpenDiagnosisOf(v, k, o.ID, "R0901")
	if err != nil {
		return err
	}
	if o.State != store.Live {
		if !isOpen {
			return in.nothing("the backup target is deleted, and no R0901 is open on it")
		}
		return in.decide(admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
			Reason: "backup target deleted; R0901 ends", Rows: []admission.DecisionRow{endDiagnosis(open, "retired")}})
	}
	kr, err := c.kindRev(v, o.KindRev)
	if err != nil {
		return err
	}
	target := view.TargetOf(kr, o)
	sb := in.storeBackup()
	hour := c.storeHour()
	now := in.wallNow()
	goodAt, _ := sb.Last.Good()
	due := c.started.Add(hour)
	if !goodAt.IsZero() {
		due = goodAt.Add(hour)
	}
	staleAt := due.Add(hour)
	if now.Before(staleAt) {
		reason := fmt.Sprintf("the store's own backup timer runs every %s; R0901 opens if backup.last names no good run newer than %s by %s",
			span(hour), stamp(goodAt.Truncate(time.Second)), stamp(staleAt.Truncate(time.Second)))
		if goodAt.IsZero() {
			reason = fmt.Sprintf("the store's own backup timer runs every %s, and backup.last names no good run; R0901 opens at %s", span(hour), stamp(staleAt.Truncate(time.Second)))
		}
		in.waitWall(staleAt, "backup_target", kinds.FieldState, "field", reason)
		if !isOpen {
			return nil
		}
		return in.decide(admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
			Reason: fmt.Sprintf("backup.last names a good run of the store's own backup at %s; R0901 ends", stamp(goodAt.Truncate(time.Second))),
			Rows:   []admission.DecisionRow{endDiagnosis(open, "ready")}})
	}
	if isOpen {
		return in.nothing("R0901 is open: the store's own newest good backup is more than two of the timer's periods old")
	}
	facts := map[string]string{"target": target.Address, "period": span(hour)}
	if goodAt.IsZero() {
		facts["newest"], facts["age"] = "never", span(now.Sub(due))
	} else {
		facts["newest"], facts["age"] = stamp(goodAt.Truncate(time.Second)), span(now.Sub(goodAt))
	}
	switch {
	case sb.Err != "":
		facts["error"] = sb.Err
	case sb.Found && !sb.Last.OK && sb.Last.Error != "":
		facts["error"] = clip(sb.Last.Error, 400)
	}
	line := "R0901"
	if decl, ok := kr.Diagnosis("R0901"); ok {
		line = diag.Render(decl, facts).Line()
	}
	return in.decide(admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
		Reason: clip("opens "+line, admission.MaxReason),
		Rows: []admission.DecisionRow{{Op: "insert", Kind: "diagnosis", ID: ident.New(), Name: o.Name,
			Fields: map[string]json.RawMessage{"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw("R0901"),
				"state": raw("open"), "facts": raw(facts)}}}})
}

// stamp is a wall time as the record and the facts keep it: RFC 3339 in UTC.
func stamp(t time.Time) string {
	if t.IsZero() {
		return ""
	}
	return t.UTC().Format(time.RFC3339Nano)
}

func parseTime(s string) time.Time {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return time.Time{}
	}
	return t
}

// short is the last eight characters of a run's identifier, for a reason or a line: the first
// ones are its time, the same for runs ordered close together.
func short(id string) string {
	if len(id) > 8 {
		return id[len(id)-8:]
	}
	return id
}

// span is a duration in whole seconds, as "24h", "1h30m" or "4s"; under a second, in ms.
func span(d time.Duration) string {
	if d < 0 {
		d = 0
	}
	if d < time.Second {
		return fmt.Sprintf("%dms", d.Milliseconds())
	}
	d = d.Round(time.Second)
	h, m, s := int64(d/time.Hour), int64(d%time.Hour/time.Minute), int64(d%time.Minute/time.Second)
	out := ""
	if h > 0 {
		out += fmt.Sprintf("%dh", h)
	}
	if m > 0 {
		out += fmt.Sprintf("%dm", m)
	}
	if s > 0 {
		out += fmt.Sprintf("%ds", s)
	}
	return out
}
