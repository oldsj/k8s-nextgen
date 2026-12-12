package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// VolumeReplaced is volume replace's answer: the plan, or the write's result.
type VolumeReplaced struct {
	Plan   *admission.Plan   `json:"plan,omitempty"`
	Result *admission.Result `json:"result,omitempty"`
}

// volumeReplace answers POST /v1/volume/replace?tenant=&name=&empty=1[&plan=1]
// (plans/home-trial.md, C6): it acknowledges a lost pinned volume, so its workloads are placed
// again with the volume empty. Refused without empty=1, and while the volume's node has a
// session and its last report has the volume made or attached. Otherwise it is a put of the
// volume with replacements one higher, by the caller, through plan or apply.
func (s *Server) volumeReplace(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	q := r.URL.Query()
	v, err := s.read(r)
	if err != nil {
		return err
	}
	t, kr, err := kindIn(v, q.Get("tenant"), "volume")
	if err != nil {
		v.Close()
		return err
	}
	name := q.Get("name")
	o, err := v.Object(t.ID, kr.Kind, name)
	if err != nil {
		v.Close()
		writeErr(w, http.StatusNotFound, fmt.Sprintf("no volume %s in %s", name, t.Path))
		return nil
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		v.Close()
		return err
	}
	rec, fixed, err := view.VolumeNodeRecord(v, k, o.ID)
	v.Close()
	if err != nil {
		return err
	}
	ckr := kr
	if !fixed || view.FStr(ckr, o, kinds.VolumeClass) != "pinned" {
		writeErr(w, http.StatusConflict, fmt.Sprintf("error[P0511] volume %s is not a pinned volume fixed on a node: there is nothing to replace", name))
		return nil
	}
	node := view.Str(k.VolumeNode, rec, "node")
	n := view.FInt(ckr, o, kinds.VolumeReplacements)
	if view.Int(k.VolumeNode, rec, "replacement") < n {
		writeErr(w, http.StatusConflict, fmt.Sprintf("error[P0511] volume %s is already replaced; its next placement fixes it again, empty", name))
		return nil
	}
	if q.Get("empty") != "1" {
		writeErr(w, http.StatusConflict, fmt.Sprintf("error[P0511] volume replace needs --empty: the data of volume %s on node %s is not copied or restored; "+
			"the volume starts empty on the node its workload is placed on next", name, node))
		return nil
	}
	if s.Nodes != nil && s.Evidence != nil {
		if in, ok, err := s.Nodes.Node(r.Context(), node); err == nil && ok && in.Session != "" {
			if vr := s.Evidence.Volume(node, o.ID); vr.State == "made" || vr.State == "attached" {
				writeErr(w, http.StatusConflict, fmt.Sprintf("error[P0511] node %s still reports volume %s present (%s): nothing is lost; "+
					"a volume is replaced only when its node is gone or reports it missing", node, name, vr.State))
				return nil
			}
		}
	}
	fields := map[string]json.RawMessage{"class": json.RawMessage(`"pinned"`),
		"size":         json.RawMessage(strconv.FormatInt(view.FInt(ckr, o, kinds.VolumeSize), 10)),
		"replacements": json.RawMessage(strconv.FormatInt(n+1, 10))}
	// The volume's backup stays as declared: on or off, its period and how many it keeps. Its
	// from_backup does not: the volume starts empty.
	if view.FHas(ckr, o, kinds.VolumeBackup) {
		b, _ := json.Marshal(view.FStr(ckr, o, kinds.VolumeBackup))
		fields["backup"] = b
	}
	if view.FHas(ckr, o, kinds.VolumeBackupEvery) {
		fields["backup_every"] = json.RawMessage(strconv.FormatInt(view.FInt(ckr, o, kinds.VolumeBackupEvery), 10))
	}
	if view.FHas(ckr, o, kinds.VolumeBackupKeep) {
		fields["backup_keep"] = json.RawMessage(strconv.FormatInt(view.FInt(ckr, o, kinds.VolumeBackupKeep), 10))
	}
	cs := admission.Changeset{Changes: []admission.Change{{Op: "put", Kind: "volume", Name: name, Fields: fields}}}
	if q.Get("plan") == "1" {
		pl, err := s.Admit.Plan(r.Context(), p, admission.PlanRequest{Tenant: t.Path, Changeset: cs})
		if err != nil {
			return err
		}
		return writeJSON(w, VolumeReplaced{Plan: &pl})
	}
	res, err := s.Admit.Apply(r.Context(), p, admission.ApplyRequest{Tenant: t.Path, Changeset: &cs})
	if err != nil {
		return err
	}
	return writeJSON(w, VolumeReplaced{Result: &res})
}

// VolumeReplace runs volume replace: a plan when plan is set, else the write.
func (c *Client) VolumeReplace(ctx context.Context, tenant, name string, empty, plan bool) (VolumeReplaced, error) {
	q := url.Values{"tenant": {tenant}, "name": {name}}
	if empty {
		q.Set("empty", "1")
	}
	if plan {
		q.Set("plan", "1")
	}
	var o VolumeReplaced
	resp, err := c.do(ctx, http.MethodPost, "/v1/volume/replace", q, nil)
	if err != nil {
		return o, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&o); err != nil {
		return o, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return o, nil
}
