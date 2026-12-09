package admission

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Secret references and the recorded version (design.md, "Secrets"; plans/home-trial.md,
// "Build log: secrets model"). A workload names a secret, and the store records which version
// each workload revision runs, in the workload's secret_versions. This file is the one place
// that writes that field:
//   - a put of a workload records the held version, else the version already recorded, else
//     the secret's latest. An author never writes it;
//   - a roll, which only the secret commands ask for, moves every workload in the tenant that
//     runs the secret and does not hold a version, in the same changeset.
//
// A reference to a secret, a field or a version that does not exist, or whose value was
// destroyed, is refused here, at plan time.

// Rejection codes for secret references.
const (
	CodeNoSecret      = "P0501" // the secret does not exist
	CodeNoSecretField = "P0502" // the version the object runs has no such field
	CodeNoSecretVer   = "P0503" // the version does not exist, or its value was destroyed
	CodeSecretRef     = "P0504" // the reference is not well formed
	CodeRecorded      = "P0505" // secret_versions is recorded by the store, not written
	CodeSecretInUse   = "P0506" // a version's value is destroyed while something runs it
	CodeOwnSecret     = "P0507" // the secret is the control plane's own: nothing names it, and nobody else writes it
)

// Roll asks that the objects running a secret move to version To. Only the secret commands
// set it, through the principal's SecretSet flag; no client can send it.
type Roll struct {
	Secret string
	To     int64
}

// SecretPlan is what a secret command's changeset does to the objects that run the secret:
// who moves, who is held and who already runs the version.
type SecretPlan struct {
	Secret string       `json:"secret"`
	To     int64        `json:"to"`
	Moves  []SecretMove `json:"moves"`
	Stays  []SecretStay `json:"stays"`
}

// SecretMove is one object the changeset moves to the version, and what that does.
type SecretMove struct {
	Kind   string `json:"kind"`
	Name   string `json:"name"`
	From   int64  `json:"from"`
	To     int64  `json:"to"`
	Effect string `json:"effect"`
}

// SecretStay is one object that runs the secret and does not move: it holds a declared
// version, or it already runs the version.
type SecretStay struct {
	Kind    string `json:"kind"`
	Name    string `json:"name"`
	Version int64  `json:"version"`
	Held    bool   `json:"held"`
}

// secretNow is a secret as it is after the changeset.
type secretNow struct {
	latest   int64
	versions map[int64]view.SecretVersion
}

// ownHelp is what to do in place of naming one of the control plane's own secrets.
const ownHelp = "the control plane makes and keeps this secret for itself; a workload that needs a key of its own gets one with nextgen secret generate NAME --tenant T"

// skipOwnCheck is a test hook: with it, plan accepts a workload that names one of the control
// plane's own secrets, and a person's secret under a reserved name, as a store written before
// those checks may hold them. The session still gives such a workload no value
// (session/serve.go), and no controller uses such a secret (secrets.Service, field).
func skipOwnCheck() bool {
	return os.Getenv("NEXTGEN_TEST_HOOKS") == "1" && os.Getenv("NEXTGEN_TEST_SKIP_OWN_SECRET_CHECK") == "1"
}

// checkSecrets records the version each workload the changeset puts runs, performs the
// changeset's roll, and refuses what cannot run. It may change objs: a workload whose only
// difference was the recorded field leaves it, and a rolled workload joins it. It returns
// what plan prints under each object, keyed "kind/name".
func (a *Admitter) checkSecrets(v store.View, t store.Tenant, rr *refResolver, p authz.Principal, cs Changeset, writer ident.ID, gen rev.Gen,
	objs *[]*pending, ev *evaluation, add func(kinds.Rejection)) (map[string][]string, error) {
	var wls, doms []*pending
	var idps []*pending // identity providers: the client secret's reference (plans/c4-sign-in.md)
	putSecret := map[string]*pending{}
	for _, pd := range *objs {
		if pd.newKR != nil || pd.row.Op == entry.Retire {
			continue
		}
		switch pd.kr.Name {
		case "workload":
			wls = append(wls, pd)
		case "domain":
			doms = append(doms, pd)
		case "identity_provider":
			idps = append(idps, pd)
		case "secret":
			putSecret[pd.row.Name] = pd
		}
	}
	roll := cs.Roll
	if !p.SecretSet {
		roll = nil
	}
	if err := a.checkDestroyed(v, t, putSecret, wls, add); err != nil {
		return nil, err
	}
	if len(wls) == 0 && len(doms) == 0 && len(idps) == 0 && roll == nil && len(putSecret) == 0 {
		return nil, nil
	}
	secKR, err := v.Kind(t.ID, "secret")
	if err != nil {
		return nil, err
	}
	versionsOf := func(o store.Object, kr kinds.KindRev) *secretNow {
		s := &secretNow{versions: map[int64]view.SecretVersion{}}
		var vs []view.SecretVersion
		s.latest, vs = view.SecretVersions(kr, o)
		for _, x := range vs {
			s.versions[x.N] = x
		}
		return s
	}
	// secret is a secret by name, for a domain's and an identity provider's credential.
	cache := map[string]*secretNow{}
	secret := func(name string) (*secretNow, error) {
		if s, ok := cache[name]; ok {
			return s, nil
		}
		var o store.Object
		kr := secKR
		if pd := putSecret[name]; pd != nil {
			o, kr = pd.object(), pd.kr
		} else {
			var err error
			o, err = v.Object(t.ID, secKR.Kind, name)
			if errors.Is(err, store.ErrNotFound) {
				cache[name] = nil
				return nil, nil
			}
			if err != nil {
				return nil, err
			}
			if kr, err = v.KindRev(o.KindRev); err != nil {
				return nil, err
			}
		}
		cache[name] = versionsOf(o, kr)
		return cache[name], nil
	}
	// secretAt is the secret a workload's resolved reference names, as it is after the
	// changeset: a workload's secrets[].secret is a reference (plans/typed-references.md,
	// slice 2), so its secret is never looked up again by name. stored is the object before
	// the changeset, nil for a secret the changeset makes.
	putByID := map[ident.ID]*pending{}
	for _, pd := range putSecret {
		putByID[pd.row.ID] = pd
	}
	secretAt := func(target ident.ID) (s *secretNow, stored *store.Object, err error) {
		if pd := putByID[target]; pd != nil && pd.row.Op == entry.Insert {
			return versionsOf(pd.object(), pd.kr), nil, nil
		}
		o, err := v.ObjectByID(target)
		if err != nil {
			return nil, nil, err
		}
		if pd := putByID[target]; pd != nil {
			return versionsOf(pd.object(), pd.kr), &o, nil
		}
		kr, err := v.KindRev(o.KindRev)
		if err != nil {
			return nil, nil, err
		}
		return versionsOf(o, kr), &o, nil
	}
	lines := map[string][]string{}
	refuse := func(code, object, field, help, format string, args ...any) {
		add(kinds.Rejection{Code: code, Object: object, Field: field, Message: fmt.Sprintf(format, args...), Help: help})
	}
	// The control plane's own secrets (view/ownsecrets.go): one made by a controller, or, in
	// the root tenant, one under a controller's reserved name, made or not.
	root := t.ID == t.Parent
	stored := func(name string) (*store.Object, error) {
		o, err := v.Object(t.ID, secKR.Kind, name)
		if errors.Is(err, store.ErrNotFound) {
			return nil, nil
		}
		if err != nil {
			return nil, err
		}
		return &o, nil
	}
	// named refuses a reference to one of the control plane's own secrets.
	named := func(object, field, name string) (bool, error) {
		o, err := stored(name)
		if err != nil {
			return false, err
		}
		owner := view.Own(v, root, name, o)
		if owner == "" {
			return false, nil
		}
		refuse(CodeOwnSecret, object, field, ownHelp, "secret %s is the control plane's own, of %s: nothing may be given it, and no object may name it", name, owner)
		return true, nil
	}
	// A secret the changeset writes. Only its controller writes one of the control plane's own.
	// One exception lets a person clear a secret of their own that sits under a reserved name
	// from before names were reserved: destroying a version's value, which writes no new version.
	for name, pd := range putSecret {
		o, err := stored(name)
		if err != nil {
			return nil, err
		}
		made, reserved := view.OwnSecret(v, root, name, o)
		owner := made
		if owner == "" {
			owner = reserved
		}
		if owner == "" || p.Controller == owner || (made == "" && skipOwnCheck()) {
			continue
		}
		fVer, _ := pd.kr.FieldByName(kinds.SecretVersion.Name)
		_, newVersion := pd.row.Set[fVer.ID]
		if made == "" && o != nil && pd.row.Op == entry.Update && !newVersion {
			continue // a person's own secret under a reserved name: destroy only
		}
		switch {
		case made != "":
			refuse(CodeOwnSecret, name, "", ownHelp, "secret %s is the control plane's own, made by %s: nobody else sets, stages, rolls, reveals or destroys it", name, made)
		case o == nil:
			refuse(CodeOwnSecret, name, "", "choose another name", "the name %s is reserved in the root tenant for %s, which makes that secret itself", name, reserved)
		default:
			refuse(CodeOwnSecret, name, "", fmt.Sprintf("destroy its versions, each with nextgen secret destroy %s --version N --tenant root; %s then makes its own", name, reserved),
				"the name %s is reserved in the root tenant for %s; this secret was made by %s before the name was reserved, and takes no new version", name, reserved, v.ActorName(o.Writer))
		}
	}
	// usable checks that version n of a secret can be run with the fields refs need.
	usable := func(object, field, name string, s *secretNow, n int64, refs []view.SecretRef) bool {
		ver, ok := s.versions[n]
		switch {
		case !ok:
			refuse(CodeNoSecretVer, object, field, fmt.Sprintf("the latest version of %s is %d", name, s.latest),
				"secret %s has no version %d", name, n)
			return false
		case ver.DestroyedAt != "":
			refuse(CodeNoSecretVer, object, field, fmt.Sprintf("nextgen secret roll %s moves the objects that run it to version %d", name, s.latest),
				"the value of secret %s version %d was destroyed at %s", name, n, ver.DestroyedAt)
			return false
		}
		good := true
		for _, r := range refs {
			if r.Secret == name && r.Field != "" && !ver.Has(r.Field) {
				refuse(CodeNoSecretField, object, field, fmt.Sprintf("version %d of %s has the fields: %s", n, name, strings.Join(ver.FieldNames(), ", ")),
					"secret %s version %d has no field %q", name, n, r.Field)
				good = false
			}
		}
		return good
	}

	// recordedBefore is what the object's secret_versions held before this changeset.
	recordedBefore := func(pd *pending, fRec kinds.Field) (kinds.Value, map[string]int64) {
		before := pd.vals[fRec.ID]
		if pd.row.Op == entry.Update {
			if old, changed := pd.row.Old[fRec.ID]; changed {
				before = old
			}
		} else {
			before = kinds.JSONValue([]byte("{}"))
		}
		prior := map[string]int64{}
		if before.JSON != nil {
			json.Unmarshal(before.JSON, &prior)
		}
		return before, prior
	}
	// record writes rec as the object's secret_versions, whatever the author sent. An author
	// who sent another value is refused; an update left with no change leaves the changeset.
	record := func(pd *pending, fRec kinds.Field, before kinds.Value, rec map[string]int64) {
		name := pd.row.Name
		b, _ := json.Marshal(rec)
		recorded := kinds.JSONValue(b)
		if pd.change > 0 {
			if given, ok := cs.Changes[pd.change-1].Fields[fRec.Name]; ok {
				var g map[string]int64
				if json.Unmarshal(given, &g) != nil || !sameVersions(g, rec) {
					refuse(CodeRecorded, name, fRec.Name,
						"leave secret_versions out; a workload holds a version by giving version in the secret's reference",
						"secret_versions is recorded by the store: which version an object runs is a decision of nextgen secret set and nextgen secret roll")
					return
				}
			}
		}
		pd.vals[fRec.ID] = recorded // for an insert, row.Set is this map
		if pd.row.Op == entry.Update {
			if kinds.Equal(before, recorded) {
				delete(pd.row.Set, fRec.ID)
				delete(pd.row.Old, fRec.ID)
			} else {
				pd.row.Set[fRec.ID], pd.row.Old[fRec.ID] = recorded, before
			}
			if len(pd.row.Set) == 0 {
				*objs = slices.DeleteFunc(*objs, func(x *pending) bool { return x == pd })
				ev.plan.Objects = append(ev.plan.Objects, ObjectDiff{Op: "unchanged", Kind: pd.kr.Name, Name: name, ID: pd.row.ID, Fields: []FieldDiff{}})
			}
		}
	}

	// A domain's credentials are one-value secrets. A credential that does not exist yet is
	// not refused, as before: the domain's reference waits, and the first `secret set` of it
	// moves the domain to version 1.
	for _, pd := range doms {
		fRec, ok := pd.kr.FieldByName(kinds.DomainSecretVers.Name)
		if !ok {
			continue
		}
		before, prior := recordedBefore(pd, fRec)
		rec, good := map[string]int64{}, true
		for _, sn := range domainCredentials(pd.kr, pd.object()) {
			if own, err := named(pd.row.Name, "credential", sn); err != nil {
				return nil, err
			} else if own {
				good = false
				continue
			}
			s, err := secret(sn)
			if err != nil {
				return nil, err
			}
			if s == nil {
				continue
			}
			n := s.latest
			if prior[sn] > 0 {
				n = prior[sn]
			}
			if !usable(pd.row.Name, "credential", sn, s, n, []view.SecretRef{{Secret: sn, Field: "value"}}) {
				good = false
				continue
			}
			rec[sn] = n
			l := fmt.Sprintf("secret %s: version %d", sn, n)
			if n != s.latest {
				l += fmt.Sprintf(" (recorded); latest is %d; nextgen secret roll %s moves it", s.latest, sn)
			}
			lines["domain/"+pd.row.Name] = append(lines["domain/"+pd.row.Name], l)
		}
		if good {
			record(pd, fRec, before, rec)
		}
	}

	// An identity provider's client secret: one field of a secret in the root tenant. Unlike a
	// domain's credential it must exist: the gateway cannot redeem a sign-in code without it,
	// so a provider that names no secret is refused, not left waiting.
	for _, pd := range idps {
		fRec, ok := pd.kr.FieldByName(kinds.ProviderSecretVers.Name)
		if !ok {
			continue
		}
		name := pd.row.Name
		before, prior := recordedBefore(pd, fRec)
		p := view.ReadProvider(pd.kr, pd.object())
		if own, err := named(name, "client_secret", p.Secret); err != nil {
			return nil, err
		} else if own {
			continue
		}
		s, err := secret(p.Secret)
		if err != nil {
			return nil, err
		}
		if s == nil {
			refuse(CodeNoSecret, name, "client_secret", fmt.Sprintf("set it first, from a file or a prompt: nextgen secret set %s --tenant %s", p.Secret, t.Path),
				"there is no secret %s in tenant %s", p.Secret, t.Path)
			continue
		}
		n := s.latest
		if prior[p.Secret] > 0 {
			n = prior[p.Secret]
		}
		if !usable(name, "client_secret", p.Secret, s, n, []view.SecretRef{{Secret: p.Secret, Field: p.SecretField}}) {
			continue
		}
		l := fmt.Sprintf("secret %s field %s: version %d, the client secret", p.Secret, p.SecretField, n)
		if n != s.latest {
			l += fmt.Sprintf(" (recorded); latest is %d; nextgen secret roll %s moves it", s.latest, p.Secret)
		}
		lines["identity_provider/"+name] = append(lines["identity_provider/"+name], l)
		record(pd, fRec, before, map[string]int64{p.Secret: n})
	}

	for _, pd := range wls {
		name := pd.row.Name
		fRec, ok := pd.kr.FieldByName(kinds.WorkloadSecretVers.Name)
		if !ok {
			continue
		}
		refs, _ := view.FSecretRefs(pd.kr, pd.object())
		before, prior := recordedBefore(pd, fRec)
		holds := map[string]int64{}
		order := []string{}
		good := true
		paths, vars := map[string]bool{}, map[string]bool{}
		var envVars []string
		sub := subFieldID(pd.kr, kinds.WorkloadSecrets.Name, "secret")
		firstAt := map[string]int{}          // secret -> the first reference's index
		resolved := map[string]resolvedRef{} // secret -> its first reference, resolved
		for i, r := range refs {
			at := fmt.Sprintf("secrets[%d]", i)
			if !kinds.ValidName(r.Secret) {
				refuse(CodeSecretRef, name, at+".secret", "", "%q is not a secret's name", r.Secret)
				good = false
				continue
			}
			if _, seen := holds[r.Secret]; !seen {
				x, _, err := rr.at(pd, sub, i)
				if err != nil {
					return nil, err
				}
				firstAt[r.Secret], resolved[r.Secret] = i, x
				holds[r.Secret] = r.Version
				order = append(order, r.Secret)
			} else if holds[r.Secret] != r.Version {
				refuse(CodeSecretRef, name, at+".version", "give every reference to "+r.Secret+" the same version, or none",
					"secret %s is named twice with different versions; a workload runs one version of a secret", r.Secret)
				good = false
			}
			switch r.Deliver {
			case "environment":
				if r.Path != "" {
					refuse(CodeSecretRef, name, at+".path", "remove path, or set deliver: file", "deliver: environment takes no path")
					good = false
				}
				if r.Field == "" && r.Variable != "" {
					refuse(CodeSecretRef, name, at+".variable", "name a field, or remove variable",
						"a whole secret becomes one variable per field, named as the field; variable names one field's")
					good = false
				}
			default:
				if r.Variable != "" {
					refuse(CodeSecretRef, name, at+".variable", "remove variable, or set deliver: environment", "deliver: file takes no variable")
					good = false
				}
				if r.Mode != "0400" && r.Mode != "0440" && r.Mode != "0444" {
					refuse(CodeSecretRef, name, at+".mode", "the default, 0400, lets only the file's owner read it",
						"mode %q is not one of 0400, 0440 and 0444: a secret's file is never writable or executable", r.Mode)
					good = false
				}
				// Where a secret's file may land is one rule, which the node applies again
				// (nodeproto/secretrule.go): below /run/secrets/ only.
				if err := nodeproto.CheckSecretPath(r.Path); err != nil {
					refuse(CodeSecretRef, name, at+".path", "give the file's path for one field, or a directory's for a whole secret, such as "+nodeproto.SecretPlace+r.Secret,
						"%v", err)
					good = false
				} else if paths[r.Path] {
					refuse(CodeSecretRef, name, at+".path", "", "the path %s is used twice", r.Path)
					good = false
				}
				paths[r.Path] = true
			}
		}
		rec := map[string]int64{}
		var deliveries []nodeproto.SecretDelivery
		for _, sn := range order {
			at := fmt.Sprintf("secrets[%d].secret", firstAt[sn])
			var s *secretNow
			var stored *store.Object
			if target := resolved[sn].ref.Target; !target.IsZero() {
				var err error
				if s, stored, err = secretAt(target); err != nil {
					return nil, err
				}
			}
			// The control plane's own secrets: one a controller made, or a reserved name in the
			// root, whether the reference resolved or not.
			if !skipOwnCheck() {
				if owner := view.Own(v, root, sn, stored); owner != "" {
					refuse(CodeOwnSecret, name, at, ownHelp, "secret %s is the control plane's own, of %s: nothing may be given it, and no object may name it", sn, owner)
					good = false
					continue
				}
			}
			if s == nil {
				hints, err := rr.hints("secret", sn)
				if err != nil {
					return nil, err
				}
				refuse(CodeNoSecret, name, at, fmt.Sprintf("set it first: nextgen secret set %s --tenant %s", sn, t.Path),
					"%s", withHints(fmt.Sprintf("there is no secret %s in tenant %s", sn, t.Path), hints))
				good = false
				continue
			}
			n, how := s.latest, ""
			switch {
			case holds[sn] > 0:
				n = holds[sn]
				how = fmt.Sprintf("held at %d (declared); latest is %d", n, s.latest)
			case prior[sn] > 0:
				n = prior[sn]
				if n != s.latest {
					how = fmt.Sprintf("runs version %d (recorded); latest is %d; nextgen secret roll %s moves it", n, s.latest, sn)
				}
			}
			if !usable(name, "secrets", sn, s, n, refs) {
				good = false
				continue
			}
			rec[sn] = n
			ver := s.versions[n]
			for _, r := range refs {
				if r.Secret != sn {
					continue
				}
				what := fmt.Sprintf("secret %s field %s", sn, r.Field)
				fields := []string{r.Field}
				if r.Field == "" {
					fields = ver.FieldNames()
					what = fmt.Sprintf("secret %s (%s)", sn, strings.Join(fields, ", "))
				}
				// The delivery as the node will be sent it, for the rule on the set as a whole.
				d := nodeproto.SecretDelivery{Secret: sn, Version: n, Field: r.Field, Deliver: "file", Path: r.Path, Variable: r.Variable, User: -1}
				if r.Deliver == "environment" {
					d.Deliver = "environment"
				} else if m, err := strconv.ParseInt(r.Mode, 8, 32); err == nil {
					d.Mode = int(m)
				}
				if r.User != nil {
					d.User = *r.User
				}
				for _, f := range fields {
					d.Values = append(d.Values, nodeproto.SecretValue{Field: f})
				}
				deliveries = append(deliveries, d)
				l := fmt.Sprintf("%s: version %d", what, n)
				if r.Deliver == "environment" {
					for _, f := range fields {
						vn := f
						if r.Field != "" && r.Variable != "" {
							vn = r.Variable
						}
						err := nodeproto.CheckSecretVariable(vn) // the same rule the node applies
						switch {
						case err != nil:
							refuse(CodeSecretRef, name, "secrets", "name the field alone and give it another variable, or deliver the secret as files",
								"field %s of secret %s cannot be the environment variable %q: %v", f, sn, vn, err)
							good = false
						case vars[vn]:
							refuse(CodeSecretRef, name, "secrets", "", "the environment variable %s is set twice", vn)
							good = false
						}
						vars[vn] = true
						envVars = append(envVars, vn)
					}
					l += ", in the environment"
				} else {
					owner := "the user the image's process runs as"
					if u := view.FStr(pd.kr, pd.object(), kinds.WorkloadUser); u != "" {
						owner = "the workload's user, " + u
					}
					if r.User != nil {
						owner = fmt.Sprintf("user %d", *r.User)
					}
					if r.Field == "" {
						l += fmt.Sprintf(", a directory at %s with one file per field", r.Path)
					} else {
						l += fmt.Sprintf(", a file at %s", r.Path)
					}
					l += fmt.Sprintf(", mode %s, owner %s, read-only, in memory", r.Mode, owner)
				}
				lines["workload/"+name] = append(lines["workload/"+name], l)
			}
			if how != "" {
				lines["workload/"+name] = append(lines["workload/"+name], fmt.Sprintf("secret %s: %s", sn, how))
			}
		}
		if len(envVars) > 0 {
			// One line per workload, whatever the number of variables.
			var plain map[string]string
			if f, ok := pd.kr.FieldByName(kinds.WorkloadEnv.Name); ok && pd.vals[f.ID].JSON != nil {
				json.Unmarshal(pd.vals[f.ID].JSON, &plain)
			}
			for _, vn := range envVars {
				if _, clash := plain[vn]; clash {
					refuse(CodeSecretRef, name, "secrets", "remove one of them", "the environment variable %s is set by env and by a secret", vn)
					good = false
				}
			}
			sort.Strings(envVars)
			lines["workload/"+name] = append(lines["workload/"+name], fmt.Sprintf(
				"environment: %d secret values are delivered as environment variables (%s), which leak into logs and crash reports; deliver: file avoids it",
				len(envVars), strings.Join(envVars, ", ")))
		}
		if !good {
			continue
		}
		// The whole set: no file inside another delivery's directory, and whatever else the
		// node would refuse before it makes the instance.
		if err := nodeproto.CheckSecretDeliveries(deliveries); err != nil {
			refuse(CodeSecretRef, name, "secrets", "give each secret its own path below "+nodeproto.SecretPlace, "%v", err)
			continue
		}
		record(pd, fRec, before, rec)
	}

	if roll == nil {
		return lines, nil
	}
	s, err := secret(roll.Secret)
	if err != nil {
		return nil, err
	}
	if s == nil {
		refuse(CodeNoSecret, roll.Secret, "", "", "there is no secret %s in tenant %s", roll.Secret, t.Path)
		return lines, nil
	}
	sp := &SecretPlan{Secret: roll.Secret, To: roll.To, Moves: []SecretMove{}, Stays: []SecretStay{}}
	ev.plan.Secret = sp
	// One of the control plane's own secrets moves nothing: no object may name it, so a new
	// version of it never waits on, restarts or is refused for an object that does. A workload
	// that names one in a store from before that rule is left as it is, and is given no value.
	if o, err := stored(roll.Secret); err != nil {
		return nil, err
	} else if made, _ := view.OwnSecret(v, root, roll.Secret, o); made == "" && skipOwnCheck() {
		// the test hook: a person's secret under a reserved name is an ordinary secret
	} else if owner := view.Own(v, root, roll.Secret, o); owner != "" {
		if p.Controller != owner {
			refuse(CodeOwnSecret, roll.Secret, "", ownHelp, "secret %s is the control plane's own, of %s: nobody else rolls it", roll.Secret, owner)
		}
		return lines, nil
	}
	wkr, err := v.Kind(t.ID, "workload")
	if err != nil {
		return nil, err
	}
	inChangeset := map[string]bool{}
	for _, pd := range *objs {
		inChangeset[pd.kr.Name+"/"+pd.row.Name] = true
	}
	// move adds the update that records the version on one object.
	move := func(o store.Object, okr kinds.KindRev, fieldName string, rec map[string]int64, effect string) {
		fRec, _ := okr.FieldByName(fieldName)
		if o.Writer != writer {
			refuse(CodeWriter, o.Name, "", "", "%s %s runs secret %s, and its writer is %s; only its writer moves it", okr.Name, o.Name, roll.Secret, v.ActorName(o.Writer))
			return
		}
		from := rec[roll.Secret]
		rec[roll.Secret] = roll.To
		b, _ := json.Marshal(rec)
		vals := map[kinds.FieldID]kinds.Value{}
		for id, x := range o.Fields {
			vals[id] = x
		}
		vals[fRec.ID] = kinds.JSONValue(b)
		*objs = append(*objs, &pending{kr: okr, vals: vals, row: entry.Row{Op: entry.Update, KindRev: o.KindRev, ID: o.ID,
			Tenant: t.ID, Name: o.Name, Rev: o.Rev.Next(gen), Prev: o.Rev, Writer: writer,
			Set: map[kinds.FieldID]kinds.Value{fRec.ID: vals[fRec.ID]}, Old: map[kinds.FieldID]kinds.Value{fRec.ID: o.Fields[fRec.ID]}}})
		sp.Moves = append(sp.Moves, SecretMove{Kind: okr.Name, Name: o.Name, From: from, To: roll.To, Effect: effect})
		lines["secret/"+roll.Secret] = append(lines["secret/"+roll.Secret],
			fmt.Sprintf("~ %s %s: %s %d -> %d; %s", okr.Name, o.Name, roll.Secret, from, roll.To, effect))
	}
	var after store.Position
	for {
		ws, nextPos, err := v.List(t.ID, wkr.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, w := range ws {
			if w.State != store.Live || inChangeset["workload/"+w.Name] {
				continue
			}
			okr, err := v.KindRev(w.KindRev)
			if err != nil {
				return nil, err
			}
			refs, rec := view.FSecretRefs(okr, w)
			uses, held := false, int64(0)
			for _, r := range refs {
				if r.Secret == roll.Secret {
					uses = true
					held = max(held, r.Version)
				}
			}
			switch {
			case !uses:
				continue
			case held > 0:
				sp.Stays = append(sp.Stays, SecretStay{Kind: "workload", Name: w.Name, Version: held, Held: true})
				lines["secret/"+roll.Secret] = append(lines["secret/"+roll.Secret],
					fmt.Sprintf("= workload %s: held at %d (declared); latest is %d; does not move", w.Name, held, s.latest))
				continue
			case rec[roll.Secret] == roll.To:
				sp.Stays = append(sp.Stays, SecretStay{Kind: "workload", Name: w.Name, Version: roll.To})
				continue
			}
			if !usable(w.Name, "secrets", roll.Secret, s, roll.To, refs) {
				continue
			}
			move(w, okr, kinds.WorkloadSecretVers.Name, rec,
				"restarts instance "+derive.Instances(w.Name, "")[0].Name+" at a new placement generation")
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	// The identity provider, which lives in the root tenant: when the secret holds its client
	// secret, it moves too, and each gateway node that serves a signed-in route is sent the new
	// value at its next assignment. Nothing restarts and nobody is signed out.
	if ikr, err := v.Kind(t.ID, "identity_provider"); err == nil && t.ID == t.Parent {
		ps, err := store.ListAll(v, t.ID, ikr.Kind)
		if err != nil {
			return nil, err
		}
		for _, o := range ps {
			if o.State != store.Live || inChangeset["identity_provider/"+o.Name] {
				continue
			}
			okr, err := v.KindRev(o.KindRev)
			if err != nil {
				return nil, err
			}
			p := view.ReadProvider(okr, o)
			if p.Secret != roll.Secret {
				continue
			}
			if p.SecretVersion == roll.To {
				sp.Stays = append(sp.Stays, SecretStay{Kind: "identity_provider", Name: o.Name, Version: roll.To})
				continue
			}
			if !usable(o.Name, "client_secret", roll.Secret, s, roll.To, []view.SecretRef{{Secret: roll.Secret, Field: p.SecretField}}) {
				continue
			}
			move(o, okr, kinds.ProviderSecretVers.Name, map[string]int64{roll.Secret: p.SecretVersion},
				"each gateway that serves a signed-in route is sent the new client secret at its node's next assignment; nothing restarts, and nobody is signed out")
		}
	}
	// Domains, which live in the root tenant: a domain that names the secret as a credential
	// moves too. Nothing restarts: its controller reads the recorded version at each attempt.
	dkr, err := v.Kind(t.ID, "domain")
	if err != nil || t.ID != t.Parent {
		return lines, nil
	}
	after = store.Position{}
	for {
		ds, nextPos, err := v.List(t.ID, dkr.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, d := range ds {
			if d.State != store.Live || inChangeset["domain/"+d.Name] {
				continue
			}
			okr, err := v.KindRev(d.KindRev)
			if err != nil {
				return nil, err
			}
			if !slices.Contains(domainCredentials(okr, d), roll.Secret) {
				continue
			}
			rec := view.DomainSecretVersions(okr, d)
			if rec[roll.Secret] == roll.To {
				sp.Stays = append(sp.Stays, SecretStay{Kind: "domain", Name: d.Name, Version: roll.To})
				continue
			}
			if !usable(d.Name, "credential", roll.Secret, s, roll.To, []view.SecretRef{{Secret: roll.Secret, Field: "value"}}) {
				continue
			}
			move(d, okr, kinds.DomainSecretVers.Name, rec, "the domain's controller uses it from its next attempt; nothing restarts")
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	return lines, nil
}

// domainCredentials are the secrets a domain names: its shared credential and each half's
// own, by name, without repeats.
func domainCredentials(kr kinds.KindRev, o store.Object) []string {
	var out []string
	for _, name := range []string{"credential", "certificates_credential", "records_credential"} {
		f, ok := kr.FieldByName(name)
		if !ok {
			continue
		}
		if s := o.Fields[f.ID].Str; s != nil && *s != "" && !slices.Contains(out, *s) {
			out = append(out, *s)
		}
	}
	return out
}

func sameVersions(a, b map[string]int64) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if b[k] != v {
			return false
		}
	}
	return true
}

// checkDestroyed refuses a secret change that marks a version destroyed while something runs
// it: a workload in the tenant whose recorded version it is, or, in the root tenant, a
// certificate whose key it is. It runs in the changeset's own turn, so no workload can take
// the version between the check and the write.
func (a *Admitter) checkDestroyed(v store.View, t store.Tenant, putSecret map[string]*pending, wls []*pending, add func(kinds.Rejection)) error {
	gone := map[string]map[int64]bool{} // secret -> versions newly destroyed
	for name, pd := range putSecret {
		was := map[int64]bool{}
		if pd.row.Op == entry.Update {
			if cur, err := v.ObjectByID(pd.row.ID); err == nil {
				if ckr, err := v.KindRev(cur.KindRev); err == nil {
					_, vs := view.SecretVersions(ckr, cur)
					for _, x := range vs {
						was[x.N] = x.DestroyedAt != ""
					}
				}
			}
		}
		_, vs := view.SecretVersions(pd.kr, pd.object())
		for _, x := range vs {
			if x.DestroyedAt != "" && !was[x.N] {
				if gone[name] == nil {
					gone[name] = map[int64]bool{}
				}
				gone[name][x.N] = true
			}
		}
	}
	if len(gone) == 0 {
		return nil
	}
	refuse := func(secret string, n int64, user string) {
		add(kinds.Rejection{Code: CodeSecretInUse, Object: secret, Field: "versions",
			Message: fmt.Sprintf("version %d of secret %s is run by %s; its value is not destroyed while anything runs it", n, secret, user),
			Help:    fmt.Sprintf("move it first: nextgen secret roll %s, or change the version %s holds", secret, user)})
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	pendingW := map[string]bool{}
	for _, pd := range wls {
		pendingW[pd.row.Name] = true
		_, rec := view.FSecretRefs(pd.kr, pd.object())
		for sn, n := range rec {
			if gone[sn][n] {
				refuse(sn, n, "workload "+pd.row.Name)
			}
		}
	}
	var after store.Position
	for {
		ws, nextPos, err := v.List(t.ID, k.Workload.Kind, after, 0)
		if err != nil {
			return err
		}
		for _, w := range ws {
			if w.State == store.Retired || pendingW[w.Name] {
				continue
			}
			wkr, err := v.KindRev(w.KindRev)
			if err != nil {
				return err
			}
			_, rec := view.FSecretRefs(wkr, w)
			for sn, n := range rec {
				if gone[sn][n] {
					refuse(sn, n, "workload "+w.Name)
				}
			}
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	if t.ID != k.Root {
		return nil
	}
	after = store.Position{}
	for {
		cs, nextPos, err := v.List(t.ID, k.Certificate.Kind, after, 0)
		if err != nil {
			return err
		}
		for _, c := range cs {
			if c.State != store.Live {
				continue
			}
			if sn, n := view.Str(k.Certificate, c, "key_secret"), view.Int(k.Certificate, c, "key_version"); gone[sn][n] {
				refuse(sn, n, "certificate "+c.Name)
			}
		}
		if nextPos.Done() {
			break
		}
		after = nextPos
	}
	// The identity provider's client secret, at the version recorded for it.
	ps, err := view.Providers(v, k)
	if err != nil {
		return err
	}
	for _, p := range ps {
		if gone[p.Secret][p.SecretVersion] {
			refuse(p.Secret, p.SecretVersion, "identity_provider "+p.Object.Name)
		}
	}
	return nil
}
