package api

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// What a person reads about backups (plans/lose-the-machine.md, L2): `view volume` and three
// figures of `status`. Nothing here reads a secret: the target's credential is a reference,
// and only the target's address, which holds no user or password (R0903), is shown.

// VolumeView is GET /v1/view/volume's answer: one volume, where its data is, and its backups.
type VolumeView struct {
	Tenant string       `json:"tenant"`
	Name   string       `json:"name"`
	ID     ident.ID     `json:"id"`
	Rev    rev.Revision `json:"rev"`
	Class  string       `json:"class"`
	Size   int64        `json:"size"`
	Node   string       `json:"node,omitempty"` // the node that holds it, once fixed
	Backup string       `json:"backup"`         // on or off
	Every  int64        `json:"every_ms"`
	Keep   int64        `json:"keep"`
	// Target is the cluster's target, nil when none is declared; Repository is the volume's
	// repository there.
	Target     *admission.BackupTarget       `json:"target,omitempty"`
	Repository string                        `json:"repository,omitempty"`
	Runs       bool                          `json:"runs"` // controller:backups is declared
	Record     *admission.VolumeBackupRecord `json:"record,omitempty"`
	NowMs      int64                         `json:"now_ms"` // the server's wall clock, for the due time
	// Set is the volume's backup set when it has more than one member (release 13, T1): each
	// member and the node it is fixed on, "" for none yet. A set on two nodes is backed up in
	// parts, one instant each.
	Set []SetMemberView `json:"set,omitempty"`
}

// viewVolume answers GET /v1/view/volume?tenant=&name=.
func (s *Server) viewVolume(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	t, kr, err := kindIn(v, q.Get("tenant"), "volume")
	if err != nil {
		return err
	}
	o, err := v.Object(t.ID, kr.Kind, q.Get("name"))
	if err != nil {
		return err
	}
	if kr, err = v.KindRev(o.KindRev); err != nil {
		return err
	}
	out := VolumeView{Tenant: t.Path, Name: o.Name, ID: o.ID, Rev: o.Rev,
		Class: view.FStr(kr, o, kinds.VolumeClass), Size: view.FInt(kr, o, kinds.VolumeSize),
		Backup: view.FStr(kr, o, kinds.VolumeBackup), Every: view.FInt(kr, o, kinds.VolumeBackupEvery),
		Keep: view.FInt(kr, o, kinds.VolumeBackupKeep), NowMs: time.Now().UnixMilli()}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	if out.Node, err = view.VolumeNode(v, k, o.ID); err != nil {
		return err
	}
	tg, has, err := admission.FindBackupTarget(v)
	if err != nil {
		return err
	}
	if has {
		out.Target = &tg
		out.Repository = admission.BackupRepository(tg.Address, t.Path, o.Name)
	}
	if out.Runs, err = admission.BackupsRun(v); err != nil {
		return err
	}
	rec, ok, err := admission.ReadVolumeBackup(v, o.ID)
	if err != nil {
		return err
	}
	if ok {
		out.Record = &rec
	}
	set, err := view.FindBackupSet(v, k, o)
	if err != nil {
		return err
	}
	if set.Joined() {
		_, at, err := set.Nodes(v, k)
		if err != nil {
			return err
		}
		for _, m := range set.Members {
			out.Set = append(out.Set, SetMemberView{Name: m.Volume.Name, Node: at[m.Volume.ID]})
		}
		slices.SortFunc(out.Set, func(a, b SetMemberView) int { return strings.Compare(a.Name, b.Name) })
	}
	return writeJSON(w, out)
}

// SetMemberView is one member of a volume's backup set, and the node it is fixed on.
type SetMemberView struct {
	Name string `json:"name"`
	Node string `json:"node,omitempty"`
}

// backupFigures are status's figures about backups: the live volumes of every tenant backed up
// to the target, declared off, and on with no target; and the target's address, or none. A
// read that fails gives no figures: status says what it can.
func (s *Server) backupFigures(r *http.Request) []store.Figure {
	v, err := s.read(r)
	if err != nil {
		return nil
	}
	defer v.Close()
	c, tg, has, err := admission.CountBackups(v)
	if err != nil {
		return nil
	}
	addr := "none"
	if has {
		addr = tg.Address
	}
	return []store.Figure{{Name: "backup_target", Value: addr}, {Name: "volumes_backed_up", Value: c.ToTarget},
		{Name: "volumes_backup_off", Value: c.Off}, {Name: "volumes_no_target", Value: c.NoTarget}}
}

// ViewVolume asks for one volume's view.
func (c *Client) ViewVolume(ctx context.Context, tenant, name string) (VolumeView, error) {
	var o VolumeView
	err := c.get(ctx, "/v1/view/volume", url.Values{"tenant": {tenant}, "name": {name}}, &o)
	return o, err
}
