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
	if m.opts.Stamp == 0 || applied == 0 {
		return ""
	}
	var n int
	if err := db.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_stamp'`).Scan(&n); err != nil {
		return "reading its stamp: " + err.Error()
	}
	if n == 0 {
		return fmt.Sprintf("state.db at applied index %d has no stamp of the release that applied it: an older release wrote it", applied)
	}
	var rel int64
	var idx uint64
	if err := db.QueryRow(`SELECT release, idx FROM store_stamp WHERE id = 1`).Scan(&rel, &idx); err != nil {
		return "reading its stamp: " + err.Error()
	}
	if idx != applied || rel > m.opts.Stamp || m.opts.SameRelease && rel != m.opts.Stamp {
		return fmt.Sprintf("state.db is at applied index %d, but its stamp says release %d applied through index %d: another release's applier wrote it, and this is release %d",
			applied, rel, idx, m.opts.Stamp)
	}
	return ""
}

// newerStore says whether db's store_info names a cluster version above this release: a later
// release's store, which the release plan refuses with its version once the member is open.
func (m *Member) newerStore(db *sql.DB) bool {
	var cv int64
	err := db.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&cv)
	return err == nil && cv > m.opts.Stamp
}
