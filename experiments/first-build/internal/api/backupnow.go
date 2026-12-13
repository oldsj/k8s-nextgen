package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// A backup now (plans/release-13.md, slice N; decisions 10 to 13). `nextgen backup now` asks;
// the ask changes no declared object, and the control plane holds it in memory (evidence,
// asks.go), where controller:backups reads it and orders the run.
//
//   - POST /v1/backup/now?tenant=T, with the volumes, from a credential that may apply in T.
//     Each volume named stands for its backup set (decision 12). Refused at once, P0526, when a
//     member may not be backed up now (decision 11, view.WhyNotNow): nothing is held then.
//   - GET /v1/backup/now?tenant=T&ask=ID: each volume's state, read from its volume_backup
//     record against the time of the ask. 404 when the ask is not held, as after a restart: the
//     command then asks again. A member that may not be backed up now refuses it here too, and
//     the ask is let go: it is not queued until a hold is lifted.
//   - POST /v1/backup/now/store, with the admin role in the root: writes backup.request beside
//     the store, for the store's backup unit (decision 13). GET reads backup.last as the server
//     last read it.

// DefaultAskLife is how long an ask is held when the command gives no timeout; at most a day.
const (
	DefaultAskLife = 10 * time.Minute
	maxAskLife     = 24 * time.Hour
	maxAskVolumes  = 64
)

// BackupNowRequest is an ask of a backup now: the volumes, by name, and how long the command
// waits, so the ask lapses then.
type BackupNowRequest struct {
	Volumes   []string `json:"volumes"`
	TimeoutMs int64    `json:"timeout_ms,omitempty"`
}

// BackupNowReply is an ask taken, and each volume's state.
type BackupNowReply struct {
	Ask     ident.ID          `json:"ask"`
	Tenant  string            `json:"tenant"`
	By      string            `json:"by"`
	At      time.Time         `json:"at"`
	Until   time.Time         `json:"until"`
	Volumes []BackupNowVolume `json:"volumes"`
}

// BackupNowVolume is one volume an ask backs up, and how far it is.
type BackupNowVolume struct {
	Name  string `json:"name"`  // the tenant below the root, then the volume: t1/db
	Named bool   `json:"named"` // named by the person, not a member of a named volume's set
	Node  string `json:"node,omitempty"`
	// State is waiting, done (a good backup taken in a run ordered since the ask) or failed
	// (that run failed, with its line).
	State   string `json:"state"`
	Backup  string `json:"backup,omitempty"`
	TakenAt string `json:"taken_at,omitempty"`
	Set     string `json:"set,omitempty"`
	Error   string `json:"error,omitempty"`
}

// StoreNowReply is the store's own backup asked for, or read: who asked and when, and
// backup.last as the server last read it.
type StoreNowReply struct {
	By    string              `json:"by,omitempty"`
	At    time.Time           `json:"at,omitzero"`
	Found bool                `json:"found"`
	Error string              `json:"error,omitempty"` // the file is there and does not read
	Last  evidence.BackupLast `json:"last"`
}

// backupNowKinds are the kinds a backup now reads that view.Kinds does not hold.
func backupNowKinds(v store.View, k view.Kinds) (rk kinds.KindRev, target view.BackupTarget, hasTarget bool, err error) {
	if rk, err = v.Kind(k.Root, "volume_backup"); errors.Is(err, store.ErrNotFound) {
		rk, err = kinds.KindRev{}, nil
	} else if err != nil {
		return
	}
	tk, err := v.Kind(k.Root, "backup_target")
	if errors.Is(err, store.ErrNotFound) {
		return rk, target, false, nil
	} else if err != nil {
		return
	}
	target, hasTarget, err = view.ReadBackupTarget(v, k, tk.Kind)
	return
}

// lineName is a volume's name for a line: its tenant below the root, then its name.
func lineName(path, name string) string {
	return strings.TrimPrefix(path+"/", kinds.RootTenant+"/") + name
}

// memberOf is the volume o as a member of its own backup set, with the workloads that mount it;
// a volume whose backup is off is in no set, and stands alone.
func memberOf(v store.View, k view.Kinds, o store.Object) (view.SetMember, view.BackupSet, error) {
	set, err := view.FindBackupSet(v, k, o)
	if err != nil {
		return view.SetMember{}, set, err
	}
	for _, m := range set.Members {
		if m.Volume.ID == o.ID {
			return m, set, nil
		}
	}
	kr, err := v.KindRev(o.KindRev)
	return view.SetMember{Volume: o, Kind: kr}, set, err
}

// refusal is P0526 for the volume named name.
func refusal(name, why string) kinds.Rejection {
	return kinds.Rejection{Code: kinds.CodeBackupNow, Message: fmt.Sprintf(kinds.BackupNowRefused, name, why)}
}

func (s *Server) backupNow(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	if s.Evidence == nil {
		return bad("this server holds no observations, so it takes no ask")
	}
	var in BackupNowRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&in); err != nil {
		return bad("the ask does not read: %v", err)
	}
	if len(in.Volumes) == 0 || len(in.Volumes) > maxAskVolumes {
		return bad("name from 1 to %d volumes", maxAskVolumes)
	}
	life := DefaultAskLife
	if in.TimeoutMs > 0 {
		life = min(max(time.Duration(in.TimeoutMs)*time.Millisecond, time.Second), maxAskLife)
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	t, kr, err := kindIn(v, r.URL.Query().Get("tenant"), "volume")
	if err != nil {
		return err
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	rk, target, hasTarget, err := backupNowKinds(v, k)
	if err != nil {
		return err
	}
	a := evidence.Ask{ID: ident.New(), Tenant: t.Path, By: p.Actor()}
	var rej []kinds.Rejection
	add := func(m view.SetMember, named bool) error {
		if i := slices.Index(a.Volumes, m.Volume.ID); i >= 0 {
			a.Named[i] = a.Named[i] || named
			return nil
		}
		why, err := view.WhyNotNow(v, k, rk, m, k.Root.String(), target, hasTarget)
		if err != nil {
			return err
		}
		if why != "" {
			rej = append(rej, refusal(lineName(t.Path, m.Volume.Name), why))
		}
		a.Volumes, a.Names, a.Named = append(a.Volumes, m.Volume.ID), append(a.Names, m.Volume.Name), append(a.Named, named)
		return nil
	}
	for _, n := range in.Volumes {
		o, err := v.Object(t.ID, kr.Kind, n)
		if err == nil && o.State != store.Live {
			err = store.ErrNotFound
		}
		if errors.Is(err, store.ErrNotFound) {
			return fmt.Errorf("%w: no volume %s in tenant %s", store.ErrNotFound, n, t.Path)
		} else if err != nil {
			return err
		}
		m, set, err := memberOf(v, k, o)
		if err != nil {
			return err
		}
		if err := add(m, true); err != nil {
			return err
		}
		for _, x := range set.Members {
			if err := add(x, false); err != nil {
				return err
			}
		}
	}
	// A control plane restored from a backup orders nothing until a person says it is the live
	// one (restore.Held), so an ask would only wait: it is refused, in the hold's own words.
	if held, why := restore.Held(); held {
		for i, n := range a.Names {
			if a.Named[i] {
				rej = append(rej, refusal(lineName(t.Path, n), why))
			}
		}
	}
	if len(rej) > 0 {
		return &admission.Rejected{Rejections: rej}
	}
	a.At = time.Now()
	a.Until = a.At.Add(life)
	if err := s.Evidence.AddAsk(a); err != nil {
		writeErr(w, http.StatusConflict, err.Error())
		return nil
	}
	out, err := s.askReply(v, k, rk, a, false)
	if err != nil {
		return err
	}
	return writeJSON(w, out)
}

func (s *Server) backupNowState(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	if s.Evidence == nil {
		return bad("this server holds no observations, so it holds no ask")
	}
	q := r.URL.Query()
	id, err := ident.Parse(q.Get("ask"))
	if err != nil {
		return bad("ask is an ask's identity")
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	t, err := v.Tenant(q.Get("tenant"))
	if err != nil {
		return err
	}
	a, ok := s.Evidence.AskByID(id)
	if !ok || a.Tenant != t.Path {
		writeErr(w, http.StatusNotFound, fmt.Sprintf("the control plane holds no ask %s in tenant %s: it was started again since, or the ask lapsed", id, t.Path))
		return nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	rk, _, _, err := backupNowKinds(v, k)
	if err != nil {
		return err
	}
	out, err := s.askReply(v, k, rk, a, true)
	var rej *admission.Rejected
	if errors.As(err, &rej) {
		s.Evidence.DropAsk(a.ID)
	}
	if err != nil {
		return err
	}
	return writeJSON(w, out)
}

// askReply is the ask a and each of its volumes' state. With check, a volume not yet backed up
// that may not be backed up now refuses the ask (P0526).
func (s *Server) askReply(v store.View, k view.Kinds, rk kinds.KindRev, a evidence.Ask, check bool) (BackupNowReply, error) {
	out := BackupNowReply{Ask: a.ID, Tenant: a.Tenant, By: a.By, At: a.At, Until: a.Until}
	_, target, hasTarget, err := backupNowKinds(v, k)
	if err != nil {
		return out, err
	}
	var rej []kinds.Rejection
	for i, id := range a.Volumes {
		bv := BackupNowVolume{Name: lineName(a.Tenant, a.Names[i]), Named: a.Named[i], State: "waiting"}
		o, err := v.ObjectByID(id)
		if errors.Is(err, store.ErrNotFound) || err == nil && o.State != store.Live {
			bv.State, bv.Error = "failed", "the volume was deleted after the ask"
			out.Volumes = append(out.Volumes, bv)
			continue
		} else if err != nil {
			return out, err
		}
		if vn, ok, err := view.VolumeNodeRecord(v, k, id); err != nil {
			return out, err
		} else if ok && view.Str(k.VolumeNode, vn, "state") == "fixed" {
			bv.Node = view.Str(k.VolumeNode, vn, "node")
		}
		rec, has, err := admission.ReadVolumeBackup(v, id)
		if err != nil {
			return out, err
		}
		askState(&bv, rec, has, a.At)
		if check && bv.State == "waiting" {
			m, _, err := memberOf(v, k, o)
			if err != nil {
				return out, err
			}
			why, err := view.WhyNotNow(v, k, rk, m, k.Root.String(), target, hasTarget)
			if err != nil {
				return out, err
			}
			if why != "" {
				rej = append(rej, refusal(bv.Name, why))
			}
		}
		out.Volumes = append(out.Volumes, bv)
	}
	if len(rej) > 0 {
		return out, &admission.Rejected{Rejections: rej}
	}
	return out, nil
}

// askState reads how far a volume is with an ask taken at at, from its record. A run ordered at
// or after the ask serves it. A set's run is known by its identity, which holds the time it was
// ordered on the control plane's clock; a run alone by its order time, and its backup by the
// time the node says it was taken, which the node's clock gives.
func askState(bv *BackupNowVolume, rec admission.VolumeBackupRecord, has bool, at time.Time) {
	if !has {
		return
	}
	runAt, _ := time.Parse(time.RFC3339Nano, rec.RunAt)
	served := !runAt.IsZero() && !runAt.Before(at)
	done := func() {
		bv.State, bv.Backup, bv.TakenAt, bv.Set = "done", rec.Newest, rec.NewestAt, rec.NewestSet
	}
	if rec.NewestSet != "" {
		if set, err := ident.Parse(rec.NewestSet); err == nil && served && !set.Time().Before(at.Truncate(time.Millisecond)) {
			done()
			return
		}
	}
	if newest, _ := time.Parse(time.RFC3339Nano, rec.NewestAt); served && rec.Run == "" && rec.Failures == 0 && rec.Newest != "" && rec.NewestSet == "" && !newest.Before(runAt) {
		done()
		return
	}
	if served && rec.Failures > 0 && (rec.Run == "" || strings.HasPrefix(rec.LastError, "set run "+last8(rec.Run)+": ")) {
		bv.State, bv.Error = "failed", rec.LastError
	}
}

// last8 is the last eight characters of a run's identity, as controller:backups's lines give it.
func last8(id string) string {
	if len(id) > 8 {
		return id[len(id)-8:]
	}
	return id
}

func (s *Server) backupNowStore(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	if s.Evidence == nil {
		return bad("this server holds no observations, so it cannot ask for the store's backup")
	}
	at := time.Now()
	if err := s.Evidence.RequestStoreBackup(evidence.StoreRequest{AskedAt: at, By: p.Actor()}); err != nil {
		return err
	}
	out := storeNow(s.Evidence.StoreBackup())
	out.By, out.At = p.Actor(), at
	return writeJSON(w, out)
}

func (s *Server) backupNowStoreState(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	if s.Evidence == nil {
		return bad("this server holds no observations")
	}
	return writeJSON(w, storeNow(s.Evidence.StoreBackup()))
}

func storeNow(sb evidence.StoreBackup) StoreNowReply {
	return StoreNowReply{Found: sb.Found, Error: sb.Err, Last: sb.Last}
}

// BackupNow asks for a backup now of volumes in tenant.
func (c *Client) BackupNow(ctx context.Context, tenant string, req BackupNowRequest) (BackupNowReply, error) {
	var out BackupNowReply
	err := c.post(ctx, "/v1/backup/now?"+url.Values{"tenant": {tenant}}.Encode(), req, &out)
	return out, err
}

// BackupNowState reads how far the ask is.
func (c *Client) BackupNowState(ctx context.Context, tenant string, ask ident.ID) (BackupNowReply, error) {
	var out BackupNowReply
	err := c.get(ctx, "/v1/backup/now", url.Values{"tenant": {tenant}, "ask": {ask.String()}}, &out)
	return out, err
}

// StoreBackupNow asks for the store's own backup.
func (c *Client) StoreBackupNow(ctx context.Context) (StoreNowReply, error) {
	var out StoreNowReply
	err := c.post(ctx, "/v1/backup/now/store", struct{}{}, &out)
	return out, err
}

// StoreBackupState reads backup.last as the server last read it.
func (c *Client) StoreBackupState(ctx context.Context) (StoreNowReply, error) {
	var out StoreNowReply
	err := c.get(ctx, "/v1/backup/now/store", nil, &out)
	return out, err
}
