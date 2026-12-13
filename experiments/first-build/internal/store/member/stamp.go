package member

import (
	"database/sql"
	"fmt"
)

// stampTable holds who applied the database's last entry: a release and the index. Each apply
// transaction writes it with store_meta's applied index (applyBatch), so the two agree in a
// database this release's applier wrote, and a log snapshot, a copy of the database, carries
// it. An older release does not know the table: when it applies an entry, the applied index
// moves and the stamp does not; when it rebuilds from the log's start, the table is missing.
const stampTable = `CREATE TABLE IF NOT EXISTS store_stamp (
	id INTEGER PRIMARY KEY CHECK (id = 1),
	release INTEGER NOT NULL,
	idx INTEGER NOT NULL)`

// stampProblem says why db, at applied index applied, is not trusted, or "" when it is, when
// the member keeps no stamp, or when nothing is applied. Two tests:
//   - the index: the stamp's index is the applied index, on every stamped store. An older
//     release's applier moves the applied index and not the stamp, so this is what catches
//     its writes, at any cluster version.
//   - the release: with SameRelease, the stamp names this release. Without it (a store this
//     release has not finalized), an earlier release's stamp is accepted: the release that
//     brings a store forward opens it at the cluster version below its own, after that
//     release's applier wrote the database, so it cannot ask for its own stamp there.
func (m *Member) stampProblem(db *sql.DB, applied uint64) string {
	why, _ := m.stampCheck(db, applied, m.opts.SameRelease, 0)
	return why
}

// stampCheck is stampProblem's two tests, with the release test given: same asks the stamp to
// name this release; otherwise it may name a release from floor up to this one. It returns the
// release the stamp names, 0 when there is none to read.
func (m *Member) stampCheck(db *sql.DB, applied uint64, same bool, floor int64) (string, int64) {
	if m.opts.Stamp == 0 || applied == 0 {
		return "", 0
	}
	var n int
	if err := db.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_stamp'`).Scan(&n); err != nil {
		return "reading its stamp: " + err.Error(), 0
	}
	if n == 0 {
		return fmt.Sprintf("state.db at applied index %d has no stamp of the release that applied it: an older release wrote it", applied), 0
	}
	var rel int64
	var idx uint64
	if err := db.QueryRow(`SELECT release, idx FROM store_stamp WHERE id = 1`).Scan(&rel, &idx); err != nil {
		return "reading its stamp: " + err.Error(), 0
	}
	if idx != applied || rel > m.opts.Stamp || rel < floor || same && rel != m.opts.Stamp {
		return fmt.Sprintf("state.db is at applied index %d, but its stamp says release %d applied through index %d: another release's applier wrote it, and this is release %d",
			applied, rel, idx, m.opts.Stamp), rel
	}
	return "", rel
}

// snapshotStamp checks the stamp of a log snapshot's copy that a rebuild has just put in place,
// at applied index applied. Which release it asks for is read from the copy alone, never from
// the database the rebuild replaced, so every start of the same directory gets the same answer.
//   - A copy at this release's cluster version, or at none it can read, must carry this
//     release's stamp: SameRelease's rule.
//   - A copy at an earlier cluster version was taken before this release's finalize entry, and
//     every entry after it is in the log, the finalize included. This release goes on from it
//     as it goes on from a store it brings forward: there too it opens a database the earlier
//     release's applier wrote at that version and applies the log after it. So its stamp may
//     name a release from the copy's cluster version up to this one. One below the copy's
//     cluster version is refused: that release applied a finalize entry above its own release.
//
// It returns the stamp's release and the copy's cluster version as well.
func (m *Member) snapshotStamp(db *sql.DB, applied uint64) (why string, rel, cv int64) {
	if err := db.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&cv); err != nil {
		cv = 0
	}
	if cv <= 0 || cv >= m.opts.Stamp {
		why, rel = m.stampCheck(db, applied, true, 0)
		return why, rel, cv
	}
	why, rel = m.stampCheck(db, applied, false, cv)
	return why, rel, cv
}

// newerStore says whether db's store_info names a cluster version above this release: a later
// release's store, which the release plan refuses with its version once the member is open.
func (m *Member) newerStore(db *sql.DB) bool {
	var cv int64
	err := db.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&cv)
	return err == nil && cv > m.opts.Stamp
}
