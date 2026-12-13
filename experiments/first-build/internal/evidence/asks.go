package evidence

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// The asks of `nextgen backup now` (plans/release-13.md, slice N; decisions 10 to 13). An ask
// changes no declared object, so nothing of it is stored: the control plane holds it here, in
// memory, and controller:backups reads it as the observation volume.asked and orders the run.
// A restart of the control plane loses every ask, and the command asks again. An ask lapses
// when the command that made it stops waiting, so it is never served long after.
//
// The store's own backup is asked for by a file (decision 13): RequestStoreBackup writes
// backup.request beside backup.last, and a systemd path unit starts the store's backup unit
// (scripts/home-trial/nextgen-backup-request.path). The server gains no power to start a unit.

// ObsVolumeAsked is an ask of a backup now: one that is taken is a change for each volume it
// names.
const ObsVolumeAsked = "volume.asked"

// BackupRequestName is the file beside the store that asks for the store's own backup.
const BackupRequestName = "backup.request"

// MaxAsks is the most asks held at once; one more is refused until one ends or lapses.
const MaxAsks = 256

// Ask is one ask of a backup now: the volumes of each set it names, who asked, when the control
// plane took it on its wall clock, and when it lapses.
type Ask struct {
	ID      ident.ID
	Tenant  string     // the tenant's path the ask was made in
	Volumes []ident.ID // every member of the set of each volume named, by identity
	Names   []string   // each volume's name for a line, in the order of Volumes
	Named   []bool     // whether the person named it, or it is a member of a named one's set
	By      string     // the actor who asked
	At      time.Time
	Until   time.Time
}

// askState is the asks held, by identity, and where backup.last is read (WatchStoreBackup).
type askState struct {
	byID     map[ident.ID]Ask
	lastPath string
}

// prune drops every ask that has lapsed. The caller holds s.mu.
func (s *Store) prune(now time.Time) {
	for id, a := range s.asks.byID {
		if !now.Before(a.Until) {
			delete(s.asks.byID, id)
		}
	}
}

// AddAsk holds a, and is a change of volume.asked for each volume it names. It refuses once
// MaxAsks are held.
func (s *Store) AddAsk(a Ask) error {
	s.mu.Lock()
	if s.asks.byID == nil {
		s.asks.byID = map[ident.ID]Ask{}
	}
	s.prune(time.Now())
	if len(s.asks.byID) >= MaxAsks {
		s.mu.Unlock()
		return fmt.Errorf("the control plane holds %d asks of a backup now, the most it holds: ask again when one has ended", MaxAsks)
	}
	s.asks.byID[a.ID] = a
	s.mu.Unlock()
	cs := make([]Change, 0, len(a.Volumes))
	for _, v := range a.Volumes {
		cs = append(cs, Change{Observation: ObsVolumeAsked, Volume: v})
	}
	s.changed(cs)
	return nil
}

// AskByID is the ask id, while it is held and has not lapsed.
func (s *Store) AskByID(id ident.ID) (Ask, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.prune(time.Now())
	a, ok := s.asks.byID[id]
	return a, ok
}

// DropAsk lets the ask id go: what it asks for is refused now. Nothing is owed any more, so it
// is no change.
func (s *Store) DropAsk(id ident.ID) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.asks.byID, id)
}

// Asked is every ask held that names the volume vol and has not lapsed, oldest first.
func (s *Store) Asked(vol ident.ID) []Ask {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.prune(time.Now())
	var out []Ask
	for _, a := range s.asks.byID {
		if slices.Contains(a.Volumes, vol) {
			out = append(out, a)
		}
	}
	slices.SortFunc(out, func(a, b Ask) int { return a.At.Compare(b.At) })
	return out
}

// StoreRequest is the content of backup.request: who asked, and when.
type StoreRequest struct {
	AskedAt time.Time `json:"asked_at"`
	By      string    `json:"by"`
}

// RequestStoreBackup writes backup.request beside backup.last, replacing it whole by rename. The
// store's backup unit removes it at its start, so a request made while a run is under way is
// still there when that run ends, and the path unit starts the unit again.
func (s *Store) RequestStoreBackup(r StoreRequest) error {
	s.mu.Lock()
	last := s.asks.lastPath
	s.mu.Unlock()
	if last == "" {
		return errors.New("this server does not read backup.last, so it cannot ask for the store's backup")
	}
	b, err := json.Marshal(r)
	if err != nil {
		return err
	}
	path := filepath.Join(filepath.Dir(last), BackupRequestName)
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
