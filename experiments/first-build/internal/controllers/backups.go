package controllers

import (
	"encoding/json"
	"errors"
	"fmt"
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

// defaultBackupEvery is a volume's period when nothing says another.
const defaultBackupEvery = 24 * time.Hour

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

// backupRun is a volume's run as its node last reported it: one of the accessors through which
// a controller's function learns what a node says (runtime.go). What-if does not evaluate this
// controller, so no hypothesis is laid over it.
func (in *invocation) backupRun(node string, vol, run ident.ID) (nodeproto.BackupRun, bool) {
	in.observe(evidence.ObsVolumeBackup, backupRunKey(vol))
	if in.c.o.Evidence == nil {
		return nodeproto.BackupRun{}, false
	}
	return in.c.o.Evidence.BackupRun(node, run)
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
	runID := ""
	if hasRec {
		runID = view.Str(rk, rec, "run")
	}

	// stop ends the ordered run and R0307: the volume is deleted, its backup is off, or there is
	// no target.
	stop := func(why, endReason string) error {
		d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID}
		var ends []string
		if isOpen {
			d.Rows = append(d.Rows, endDiagnosis(stale, endReason))
			ends = append(ends, "R0307 ends")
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
	node := ""
	if vn, ok, err := view.VolumeNodeRecord(v, k, o.ID); err != nil {
		return err
	} else if ok && view.Str(k.VolumeNode, vn, "state") == "fixed" {
		node = view.Str(k.VolumeNode, vn, "node")
	}
	if node == "" {
		return in.waitRead("volume_node", kinds.FieldState, "until volume %s is fixed on a node: a volume is backed up once a node holds it", name)
	}
	// The hold is logged once, by an invocation and not by an evaluation for explain.
	if held, _ := restore.Held(); held && (in.dry != nil || c.held("backups")) {
		return in.waitLive("until a person says this control plane is the live one: it was restored from a backup, and until then no backup is ordered and R0307 does not open")
	}

	p := c.backupPeriod(vkr, o)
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
	good := false
	var waits []time.Time

	// 1. The run in flight: good, failed, or not ended within one period.
	if runID != "" {
		run, _ := ident.Parse(runID)
		rep, ok := in.backupRun(node, o.ID, run)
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
			said = append(said, fmt.Sprintf("run %s made backup %s, which the target lists", short(runID), clip(rep.Backup, 64)))
		case ok && rep.State == "done":
			fail = fmt.Sprintf("node %s reported run %s done, and the target does not list its backup", node, short(runID))
		case ok && rep.State == "failed":
			fail = strings.TrimSpace(rep.Error)
			if fail == "" {
				fail = fmt.Sprintf("node %s reported run %s failed, with no line", node, short(runID))
			}
		case runAt.IsZero() || !now.Before(runAt.Add(p)):
			fail = fmt.Sprintf("node %s did not end run %s within one period, %s", node, short(runID), span(p))
			if ok && rep.State == "running" {
				fail = fmt.Sprintf("node %s reported run %s running for a whole period, %s", node, short(runID), span(p))
			}
		default:
			waits = append(waits, runAt.Add(p))
		}
		if fail != "" {
			failures++
			lastErr = clip(fail, 1024)
			fields["failures"], fields["last_error"] = raw(failures), raw(lastErr)
			said = append(said, fmt.Sprintf("run %s failed: %s", short(runID), clip(fail, 200)))
		}
		if good || fail != "" {
			runID = ""
			fields["run"] = raw("")
		}
	}
	if due.UnixMilli() != dueMs {
		fields["due_ms"] = raw(due.UnixMilli())
	}

	// 2. A run ordered when owed, one at a time.
	if runID == "" {
		next := due
		if failures > 0 && !runAt.IsZero() {
			if r := runAt.Add(retryAfter(p)); r.After(next) {
				next = r
			}
		}
		if now.Before(next) {
			waits = append(waits, next)
		} else {
			run := ident.New()
			fields["run"], fields["run_at"] = raw(run.String()), raw(stamp(now))
			said = append(said, fmt.Sprintf("orders run %s on node %s", short(run.String()), node))
			waits = append(waits, now.Add(p))
		}
	}

	// 3. R0307: a run was owed and a whole period passed with no good backup.
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID}
	staleAt := due.Add(p)
	switch {
	case isOpen && good:
		d.Rows = append(d.Rows, endDiagnosis(stale, "ready"))
		said = append(said, "R0307 ends")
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
		if !at.IsZero() {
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
