package secrets

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
)

// The control plane's own secrets across a fresh store (plans/recoverable.md, A3 and decision
// 6). A controller writes its own secret with WriteOwn: the version holds exactly the fields it
// names, and a mark, an HMAC-SHA-256 under a key derived from the root key with its own label,
// over the controller, the secret's name and every other field. Only this write path adds a
// mark, and it adds one only for the controller that owns the name, so a version whose mark
// verifies was written by that controller under this root key: no person, agent or other
// tenant can make one, the test hook that lets a person write under a reserved name included.
// The mark is not secret; it proves who wrote the version, never what it holds.
//
// EarlierOwn reads a controller's own secret from an earlier store's sealed file (AdoptName) and
// checks its mark. A version written before marks existed has none, and is not taken.

// MarkField is the field of a controller's own secret that holds its mark.
const MarkField = "mark"

// markInfo is the HKDF label of the key marks are made under: this use's alone.
const markInfo = "nextgen own secret mark v1"

// ownMark is the mark of a version of controller's secret name that holds fields (MarkField
// aside): each field's name and value, in name order, each with its length, so no two sets of
// fields give the same input.
func (f *File) ownMark(controller, name string, fields map[string][]byte) string {
	h := hmac.New(sha256.New, f.markKey)
	h.Write([]byte("nextgen own secret\x00" + controller + "\x00" + name + "\x00"))
	names := make([]string, 0, len(fields))
	for k := range fields {
		if k != MarkField {
			names = append(names, k)
		}
	}
	slices.Sort(names)
	var n [8]byte
	for _, k := range names {
		binary.BigEndian.PutUint64(n[:], uint64(len(k)))
		h.Write(n[:])
		h.Write([]byte(k))
		binary.BigEndian.PutUint64(n[:], uint64(len(fields[k])))
		h.Write(n[:])
		h.Write(fields[k])
	}
	return hex.EncodeToString(h.Sum(nil))
}

// marked says whether fields carry the mark of controller's secret name.
func (f *File) marked(controller, name string, fields map[string][]byte) bool {
	m, ok := fields[MarkField]
	return ok && hmac.Equal(m, []byte(f.ownMark(controller, name, fields)))
}

// WriteOwn writes a version of one of the control plane's own secrets in the root tenant, for
// the controller that owns its name: exactly the fields given, each non-empty (any other field
// the latest version holds is unset), and the mark. adopted records the version as imported:
// taken from an earlier store's sealed file. It gives the version that holds the fields.
func (s *Service) WriteOwn(ctx context.Context, p authz.Principal, name string, fields map[string][]byte, adopted bool) (int64, error) {
	if p.Controller == "" || derive.ReservedSecret(name) != p.Controller {
		return 0, fmt.Errorf("secret %s is not %s's own; only the controller a reserved name belongs to writes it with its mark", name, p.Controller)
	}
	if _, ok := fields[MarkField]; ok {
		return 0, fmt.Errorf("secret %s: the field %s is the mark's, which the server makes", name, MarkField)
	}
	set := make(map[string][]byte, len(fields)+1)
	for k, v := range fields {
		set[k] = v
	}
	set[MarkField] = []byte(s.Provider.ownMark(p.Controller, name, fields))
	var unset []string
	cur, err := s.current(ctx, "root", name)
	if err != nil {
		return 0, err
	}
	if last, ok := cur.version(cur.latest); ok {
		for _, f := range last.FieldNames() {
			if _, keep := set[f]; !keep {
				unset = append(unset, f)
			}
		}
	}
	r, err := s.Set(ctx, p, SetRequest{Tenant: "root", Name: name, Set: set, Unset: unset, Imported: adopted}, false)
	if err != nil {
		return 0, err
	}
	if len(r.Plan.Rejections) > 0 {
		return 0, fmt.Errorf("secret %s refused: %s", name, r.Plan.Rejections[0].Code+" "+r.Plan.Rejections[0].Message)
	}
	return r.Version, nil
}

// EarlierOwn gives the fields of the highest version of one of the control plane's own secrets
// that an earlier store's sealed file (AdoptName) holds in its root tenant, and that version's
// number, for the controller p that owns the name. It writes nothing, and the caller clears
// the fields. With no earlier file, or no such secret in its root tenant, it gives nothing
// and no error: there is nothing to adopt, and nothing to say on every new domain while the
// file stays. Each refusal says why and holds no value: a controller that does not own the
// name; a file with no map of tenants; a name held under two identities; a version that does not open under the root key; a version with no mark, or a
// mark that is not p's for these fields (a build before marks wrote it, or someone else did).
func (s *Service) EarlierOwn(p authz.Principal, name string) (map[string][]byte, int64, error) {
	if p.Controller == "" || derive.ReservedSecret(name) != p.Controller {
		return nil, 0, fmt.Errorf("secret %s is not %s's own", name, p.Controller)
	}
	f := s.Provider
	if f.adopt == nil {
		return nil, 0, nil
	}
	offers, err := f.offers("root")
	if err != nil {
		return nil, 0, errors.New(trimRefused(err))
	}
	o := offers[name]
	switch {
	case o == nil:
		return nil, 0, nil
	case o.twice:
		return nil, 0, fmt.Errorf("%s holds secret %s under two identities that both had the root tenant's path", AdoptName, name)
	}
	n := o.versions[len(o.versions)-1]
	fields, err := f.adopt.Get(o.tenant, name, n)
	if err != nil {
		return nil, n, err // never a value
	}
	if !f.marked(p.Controller, name, fields) {
		clearAll(fields)
		return nil, n, fmt.Errorf("version %d carries no mark of %s, or one that is not for its fields: it was not written by %s's own write path under this root key (a build before marks, or someone else)", n, p.Controller, p.Controller)
	}
	delete(fields, MarkField)
	return fields, n, nil
}

// trimRefused is a refusal's text without its "refused: error[CODE]" prefix, for a reason.
func trimRefused(err error) string {
	msg := strings.TrimPrefix(err.Error(), ErrRefused.Error()+": ")
	if strings.HasPrefix(msg, "error[") {
		if _, rest, ok := strings.Cut(msg, "] "); ok {
			msg = rest
		}
	}
	return msg
}
