package store

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
)

// refuseNewer refuses a store whose database says a newer release brought it forward, before
// the member opens it: before a rebuild, a clean-stop marker taken or an entry applied, so a
// later release's store is left as it was. It reads state.db through a read-only connection;
// a missing or unreadable file, or one without store_info, is left to the release plan,
// which reads the store once it is applied (admission's ReadPlan). It returns the cluster
// version it read, 0 if none.
//
// A store from FirstStamped up to this release, or one whose version could not be read, is
// stamped, and its stamp's index is checked against the applied index. Only one at this
// release's cluster version, or of unknown version, must carry this release's stamp
// (member.Options.SameRelease): one this release has not yet finalized carries an earlier
// release's. An older store is refused once it is applied (P0521, or the release plan's
// refusal), and its database is left for its own release.
func refuseNewer(dir string) (int, error) {
	path := filepath.Join(dir, "state.db")
	if _, err := os.Stat(path); err != nil {
		return 0, nil
	}
	// With no write-ahead log left, as after a clean stop, the file is read as immutable, so
	// no -wal or -shm file is made beside it and a refused start leaves the directory as it
	// was. With one, it is read through it.
	mode := "immutable=1"
	if fi, err := os.Stat(path + "-wal"); err == nil && fi.Size() > 0 {
		mode = "mode=ro"
	}
	db, err := sql.Open("sqlite", "file:"+path+"?"+mode)
	if err != nil {
		return 0, nil
	}
	defer db.Close()
	var n int
	if err := db.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_info'`).Scan(&n); err != nil || n == 0 {
		return 0, nil
	}
	var cv int
	if err := db.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&cv); err != nil {
		return 0, nil
	}
	if cv > release.Version {
		return cv, fmt.Errorf("this store is at cluster version %d, above release %d: a release does not open a store that a newer release brought forward (%s); start it with release %d or later",
			cv, release.Version, kinds.CodeStoreNewer, cv)
	}
	return cv, nil
}

// FirstStamped is the first release whose applier writes store_stamp.
const FirstStamped = 5
