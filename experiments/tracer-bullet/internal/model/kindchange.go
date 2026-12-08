package model

// Round 2: changing a kind through plan and apply, with a migration.
//
// A migration is a short list of declarative steps from a closed set, applied in
// order to each object's fields:
//
//	{"rename": "port", "to": "ports"}        move a field's value to a new name
//	{"convert": "ports", "fn": "wrap_list"}  apply one built-in function to a field's value
//	{"default": "stop_grace_s", "value": 10} set a field that is absent
//	{"drop": "legacy"}                       remove a field (lossy, listed in the plan)
//
// Functions are fixed, pure and built into the server. A partial function needs a
// "value" to use where it has no answer, or the migration is not total.

import (
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"tracerbullet/internal/store"
)

type Step struct {
	Rename  string          `json:"rename,omitempty"`
	To      string          `json:"to,omitempty"`
	Convert string          `json:"convert,omitempty"`
	Fn      string          `json:"fn,omitempty"`
	Default string          `json:"default,omitempty"`
	Drop    string          `json:"drop,omitempty"`
	Value   json.RawMessage `json:"value,omitempty"`
}

type Migration struct {
	Steps []Step `json:"steps"`
}

func (st Step) String() string {
	switch {
	case st.Rename != "":
		return fmt.Sprintf("rename %s to %s", st.Rename, st.To)
	case st.Convert != "":
		s := fmt.Sprintf("convert %s with %s", st.Convert, st.Fn)
		if st.Value != nil {
			s += ", or " + string(st.Value) + " where it has no answer"
		}
		return s
	case st.Default != "":
		return fmt.Sprintf("set %s to %s where absent", st.Default, string(st.Value))
	case st.Drop != "":
		return "drop " + st.Drop
	}
	return "?"
}

// fn is one built-in conversion.
type fn struct {
	out   func(in string) (string, bool) // result type for an input type
	total bool                           // defined for every value of the input type
	why   string                         // why it is not total
	lossy string                         // what it can lose, "" if nothing
	apply func(v any) (any, bool, string)
}

var fns = map[string]fn{
	"wrap_list": {
		out: func(t string) (string, bool) {
			if t == "int" || t == "string" {
				return "list<" + t + ">", true
			}
			return "", false
		},
		total: true,
		apply: func(v any) (any, bool, string) { return []any{v}, true, "" },
	},
	"first_of_list": {
		out: func(t string) (string, bool) {
			if t == "list<int>" || t == "list<string>" {
				return strings.TrimSuffix(strings.TrimPrefix(t, "list<"), ">"), true
			}
			return "", false
		},
		why:   "an empty list has no first element",
		lossy: "every element after the first",
		apply: func(v any) (any, bool, string) {
			l, _ := v.([]any)
			if len(l) == 0 {
				return nil, false, ""
			}
			lost := ""
			if len(l) > 1 {
				b, _ := json.Marshal(l[1:])
				lost = "drops " + string(b)
			}
			return l[0], true, lost
		},
	},
	"int_to_string": {
		out: func(t string) (string, bool) { return "string", t == "int" },
		total: true,
		apply: func(v any) (any, bool, string) {
			f, _ := v.(float64)
			return strconv.FormatInt(int64(f), 10), true, ""
		},
	},
	"string_to_int": {
		out: func(t string) (string, bool) { return "int", t == "string" },
		why:   "a string that is not a number has no integer",
		apply: func(v any) (any, bool, string) {
			s, _ := v.(string)
			n, err := strconv.Atoi(strings.TrimSpace(s))
			if err != nil {
				return nil, false, ""
			}
			return n, true, ""
		},
	},
	"join_words": {
		out: func(t string) (string, bool) { return "string", t == "list<string>" },
		total: true,
		lossy: "the boundaries between elements that contain spaces",
		apply: func(v any) (any, bool, string) {
			l, _ := v.([]any)
			var parts []string
			lost := ""
			for _, x := range l {
				s := fmt.Sprint(x)
				if strings.ContainsAny(s, " \t") {
					lost = "element boundaries lost"
				}
				parts = append(parts, s)
			}
			return strings.Join(parts, " "), true, lost
		},
	},
}

// checkMigration is the static check: it flows field types through the steps and
// compares the result with the new kind. With no migration it decides whether the
// change is compatible.
func checkMigration(old, nw *KindSchema, m *Migration) (rej []Rejection, notes []string) {
	types := map[string]string{}
	for _, f := range old.Fields {
		types[f.Name] = f.Type
	}
	var steps []Step
	if m != nil {
		steps = m.Steps
	}
	for i, st := range steps {
		path := fmt.Sprintf("migration.steps[%d]", i)
		switch {
		case st.Rename != "":
			if _, ok := types[st.Rename]; !ok {
				rej = append(rej, Rejection{"P0305", path, fmt.Sprintf("rename: there is no field %q at this step", st.Rename)})
				continue
			}
			if _, ok := types[st.To]; ok || st.To == "" {
				rej = append(rej, Rejection{"P0305", path, fmt.Sprintf("rename: the target %q is empty or already exists", st.To)})
				continue
			}
			types[st.To] = types[st.Rename]
			delete(types, st.Rename)
		case st.Convert != "":
			t, ok := types[st.Convert]
			if !ok {
				rej = append(rej, Rejection{"P0305", path, fmt.Sprintf("convert: there is no field %q at this step", st.Convert)})
				continue
			}
			f, ok := fns[st.Fn]
			if !ok {
				rej = append(rej, Rejection{"P0306", path, fmt.Sprintf("there is no built-in function %q (there are: %s)", st.Fn, fnNames())})
				continue
			}
			out, ok := f.out(t)
			if !ok {
				rej = append(rej, Rejection{"P0305", path, fmt.Sprintf("%s does not take a %s (the field %q is %s at this step)", st.Fn, t, st.Convert, t)})
				continue
			}
			if !f.total && st.Value == nil {
				rej = append(rej, Rejection{"P0303", path, fmt.Sprintf("the migration is not total: %s is partial (%s); give a \"value\" to use there", st.Fn, f.why)})
			}
			if !f.total && st.Value != nil {
				notes = append(notes, fmt.Sprintf("%s is partial (%s); %s is used there, and the plan lists every object where that happens", st.Fn, f.why, string(st.Value)))
			}
			if f.lossy != "" {
				notes = append(notes, fmt.Sprintf("lossy: %s on %s can lose %s", st.Fn, st.Convert, f.lossy))
			}
			types[st.Convert] = out
		case st.Default != "":
			if _, ok := types[st.Default]; ok {
				rej = append(rej, Rejection{"P0305", path, fmt.Sprintf("default: the field %q already exists at this step", st.Default)})
				continue
			}
			nf := nw.field(st.Default)
			if nf == nil {
				rej = append(rej, Rejection{"P0304", path, fmt.Sprintf("default: the new kind has no field %q", st.Default)})
				continue
			}
			if _, r, _ := validate(&KindSchema{Fields: []FieldSpec{*nf}}, "value", map[string]json.RawMessage{nf.Name: st.Value}); len(r) > 0 {
				rej = append(rej, Rejection{"P0305", path, "default: " + r[0].Message})
				continue
			}
			types[st.Default] = nf.Type
		case st.Drop != "":
			if _, ok := types[st.Drop]; !ok {
				rej = append(rej, Rejection{"P0305", path, fmt.Sprintf("drop: there is no field %q at this step", st.Drop)})
				continue
			}
			notes = append(notes, fmt.Sprintf("lossy: drop %s removes its values; the plan lists them", st.Drop))
			delete(types, st.Drop)
		default:
			rej = append(rej, Rejection{"P0306", path, "a step is one of rename, convert, default, drop"})
		}
	}
	for _, f := range nw.Fields {
		t, ok := types[f.Name]
		if ok && t != f.Type {
			msg := fmt.Sprintf("the field %q is %s in the old kind and %s in the new one", f.Name, t, f.Type)
			if m != nil {
				msg = fmt.Sprintf("after the migration the field %q is %s, but the new kind says %s", f.Name, t, f.Type)
			}
			rej = append(rej, Rejection{"P0301", "fields." + f.Name, msg + "; a migration must convert it"})
		}
		if !ok && f.Required && f.Default == nil {
			rej = append(rej, Rejection{"P0301", "fields." + f.Name, fmt.Sprintf("the new required field %q has no default, so existing objects have no value; add a default step", f.Name)})
		}
	}
	var left []string
	for k := range types {
		if nw.field(k) == nil {
			left = append(left, k)
		}
	}
	sort.Strings(left)
	for _, k := range left {
		msg := fmt.Sprintf("the field %q is removed and existing objects hold it; a migration must rename or drop it", k)
		if m != nil {
			msg = fmt.Sprintf("after the migration objects still hold %q, which the new kind does not have; rename or drop it", k)
		}
		rej = append(rej, Rejection{"P0301", "fields." + k, msg})
	}
	return rej, notes
}

func fnNames() string {
	var n []string
	for k := range fns {
		n = append(n, k)
	}
	sort.Strings(n)
	return strings.Join(n, ", ")
}

// runMigration applies the steps to one object's fields. lost lists what is not kept.
func runMigration(m *Migration, in map[string]json.RawMessage) (map[string]json.RawMessage, []string) {
	out := map[string]json.RawMessage{}
	for k, v := range in {
		out[k] = v
	}
	if m == nil {
		return out, nil
	}
	var lost []string
	for _, st := range m.Steps {
		switch {
		case st.Rename != "":
			if v, ok := out[st.Rename]; ok {
				out[st.To] = v
				delete(out, st.Rename)
			}
		case st.Convert != "":
			v, ok := out[st.Convert]
			if !ok || string(v) == "null" {
				continue
			}
			var x any
			json.Unmarshal(v, &x)
			y, ok, l := fns[st.Fn].apply(x)
			if !ok {
				out[st.Convert] = st.Value
				lost = append(lost, fmt.Sprintf("%s: %s has no answer for %s; set to %s", st.Convert, st.Fn, string(v), string(st.Value)))
				continue
			}
			if l != "" {
				lost = append(lost, fmt.Sprintf("%s: %s %s", st.Convert, st.Fn, l))
			}
			out[st.Convert] = mustRaw(y)
		case st.Default != "":
			if _, ok := out[st.Default]; !ok {
				out[st.Default] = st.Value
			}
		case st.Drop != "":
			if v, ok := out[st.Drop]; ok {
				lost = append(lost, fmt.Sprintf("%s: dropped (was %s)", st.Drop, string(v)))
				delete(out, st.Drop)
			}
		}
	}
	return out, lost
}

func mustRaw(v any) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}

// ConvertForward converts fields written under kind revision from to the current
// revision to, through the migration recorded on each kind revision in between.
func ConvertForward(s *store.Store, kind string, fields map[string]json.RawMessage, from, to int) (map[string]json.RawMessage, []string, error) {
	var lost []string
	for r := from + 1; r <= to; r++ {
		ks, err := KindAt(s, kind, r)
		if err != nil {
			return nil, nil, err
		}
		var l []string
		fields, l = runMigration(ks.Migration, fields)
		for _, x := range l {
			lost = append(lost, fmt.Sprintf("kind revision %d: %s", r, x))
		}
	}
	return fields, lost, nil
}

type Conversion struct {
	Name         string          `json:"name"`
	FromKindRev  int             `json:"from_kind_revision"`
	ToKindRev    int             `json:"to_kind_revision"`
	Input        json.RawMessage `json:"input"`
	Converted    json.RawMessage `json:"converted"`
	Message      string          `json:"message"`
}

// acceptOldShape tries the input against older kind revisions the kind still
// accepts, and converts it forward. ADR 0002: the source is told, not overridden.
func acceptOldShape(s *store.Store, ks *KindSchema, kindRev int, c Change) (map[string]json.RawMessage, []store.Ref, int, *Conversion) {
	for r := kindRev - 1; r >= 1 && ks.AcceptFrom > 0 && r >= ks.AcceptFrom; r-- {
		old, err := KindAt(s, c.Kind, r)
		if err != nil {
			return nil, nil, 0, nil
		}
		f, rej, _ := validate(old, c.Name, c.Fields)
		if len(rej) > 0 {
			continue
		}
		conv, _, err := ConvertForward(s, c.Kind, f, r, kindRev)
		if err != nil {
			return nil, nil, 0, nil
		}
		f2, rej2, refs := validate(ks, c.Name, conv)
		if len(rej2) > 0 {
			continue
		}
		var changed []string
		for k, v := range f2 {
			if ov, ok := f[k]; !ok || !jsonEqual(ov, v) {
				o := "absent"
				if ok {
					o = string(ov)
				}
				changed = append(changed, fmt.Sprintf("%s %s -> %s", k, o, string(v)))
			}
		}
		for k, v := range f {
			if _, ok := f2[k]; !ok {
				changed = append(changed, fmt.Sprintf("%s %s -> absent", k, string(v)))
			}
		}
		sort.Strings(changed)
		in, _ := json.Marshal(c.Fields)
		out, _ := json.Marshal(f2)
		msg := fmt.Sprintf("W0301 %s %s is written in the shape of kind revision %d; %s is now at revision %d. "+
			"The server converted it with the kind's migration (%s). Update the source: revision %d shapes are accepted until a later kind change contracts.",
			c.Kind, c.Name, r, c.Kind, kindRev, strings.Join(changed, ", "), ks.AcceptFrom)
		return f2, refs, r, &Conversion{Name: c.Name, FromKindRev: r, ToKindRev: kindRev, Input: in, Converted: out, Message: msg}
	}
	return nil, nil, 0, nil
}

// ---- the plan for a kind change ----

type Rewrite struct {
	Tenant  string               `json:"tenant"`
	Name    string               `json:"name"`
	ID      string               `json:"id"`
	Writer  string               `json:"writer"`
	FromRev int                  `json:"from_revision"`
	ToRev   int                  `json:"to_revision"`
	Fields  map[string]FieldDiff `json:"fields"`
	Lost    []string             `json:"lost,omitempty"`
}

type OldShapeWriter struct {
	Actor      string   `json:"actor"`
	KindRev    int      `json:"kind_revision"`
	LastIndex  int64    `json:"last_log_index"`
	Tenants    []string `json:"tenants"`
	Objects    []string `json:"objects"`
}

type KindChangePlan struct {
	Kind           string           `json:"kind"`
	FromRevision   int              `json:"from_revision"`
	ToRevision     int              `json:"to_revision"`
	Compatibility  string           `json:"compatibility"` // new | compatible | incompatible with migration | incompatible
	FieldChanges   []string         `json:"field_changes"`
	Migration      []string         `json:"migration,omitempty"`
	MigrationActor string           `json:"migration_actor,omitempty"`
	Checks         []string         `json:"checks"`
	Rewrites       []Rewrite        `json:"rewrites"`
	Untouched      []string         `json:"untouched"` // objects valid as they are
	ByTenant       map[string]int   `json:"by_tenant"`
	OldShape       []OldShapeWriter `json:"old_shape_writers"`
	AcceptFrom     int              `json:"accept_from"`
	ReferringKinds []string         `json:"referring_kinds"`
	CodeReaders    []string         `json:"code_readers"`
	Lossy          []string         `json:"lossy"`
	OneEntry       string           `json:"one_entry"`
}

// reservedColumns are the columns every kind's logical table has.
var reservedColumns = map[string]bool{"id": true, "tenant": true, "name": true, "rev": true, "writer": true,
	"changeset": true, "log_index": true, "kind_rev": true, "belongs_to": true, "op": true, "actor": true, "cause": true, "at": true}

var fieldName = regexp.MustCompile(`^[a-z][a-z0-9_]*$`)

var knownTypes = map[string]bool{"string": true, "int": true, "list<string>": true, "list<int>": true, "enum": true,
	"object": true, "list<object>": true, "bool": true, "number": true}

// builtinReaders is what the control plane's own Go code reads from each kind.
// ADR 0001's consequence made concrete: kinds are data, but the scheduler and the
// node assignment are code. This server build understands both port and ports.
var builtinReaders = map[string]map[string]string{
	"workload": {
		"image":     "node assignment",
		"command":   "node assignment",
		"port":      "node assignment (this build also reads ports)",
		"ports":     "node assignment",
		"lifecycle": "outcome controller (job or service)",
		"calls":     "references (plan, delete protection)",
	},
}

// metaValidate is the bootstrap answer: the kind of kinds is not validated by a
// kind object but by the type system compiled into the server.
func metaValidate(ks *KindSchema, kinds map[string]bool, self string) []Rejection {
	var rej []Rejection
	if ks.Class != "declared" && ks.Class != "decision" {
		rej = append(rej, Rejection{"P0102", "fields.class", "class must be declared or decision"})
	}
	seen := map[string]bool{}
	for i, f := range ks.Fields {
		path := fmt.Sprintf("fields.fields[%d]", i)
		if !fieldName.MatchString(f.Name) || seen[f.Name] {
			rej = append(rej, Rejection{"P0102", path, fmt.Sprintf("field name %q is not a lower-case identifier or is repeated", f.Name)})
		}
		seen[f.Name] = true
		if reservedColumns[f.Name] {
			rej = append(rej, Rejection{"P0102", path, fmt.Sprintf("field name %q is a system column of every kind's table", f.Name)})
		}
		t := f.Type
		if strings.HasPrefix(t, "list<ref:") {
			target := strings.TrimSuffix(strings.TrimPrefix(t, "list<ref:"), ">")
			if !kinds[target] && target != self {
				rej = append(rej, Rejection{"P0104", path, fmt.Sprintf("there is no kind %q to refer to", target)})
			}
		} else if !knownTypes[t] {
			rej = append(rej, Rejection{"P0102", path, fmt.Sprintf("type %q is not in the type system (string, int, enum, list<string>, list<int>, list<ref:KIND>)", t)})
		}
		if t == "enum" && len(f.Values) == 0 {
			rej = append(rej, Rejection{"P0102", path, "an enum needs values"})
		}
		if f.Default != nil {
			if _, r, _ := validate(&KindSchema{Fields: []FieldSpec{f}}, "default", map[string]json.RawMessage{f.Name: f.Default}); len(r) > 0 {
				rej = append(rej, Rejection{"P0102", path + ".default", r[0].Message})
			}
		}
	}
	return rej
}

func bounds(f *FieldSpec) string {
	s := ""
	if f.Min != nil {
		s += fmt.Sprintf(" min %d", *f.Min)
	}
	if f.Max != nil {
		s += fmt.Sprintf(" max %d", *f.Max)
	}
	return s
}

func describeField(f *FieldSpec) string {
	s := f.Type + bounds(f)
	if f.Required {
		s += ", required"
	}
	if f.Default != nil {
		s += ", default " + string(f.Default)
	}
	if f.Type == "enum" {
		s += " {" + strings.Join(f.Values, ",") + "}"
	}
	return s
}

func fieldChanges(old, nw *KindSchema) []string {
	var out []string
	for _, f := range nw.Fields {
		o := old.field(f.Name)
		f := f
		switch {
		case o == nil:
			out = append(out, fmt.Sprintf("+ %s (%s)", f.Name, describeField(&f)))
		case describeField(o) != describeField(&f) || bounds(o) != bounds(&f):
			out = append(out, fmt.Sprintf("~ %s (%s -> %s)", f.Name, describeField(o), describeField(&f)))
		}
	}
	for _, f := range old.Fields {
		if nw.field(f.Name) == nil {
			f := f
			out = append(out, fmt.Sprintf("- %s (%s)", f.Name, describeField(&f)))
		}
	}
	return out
}

// evaluateKind plans a put of a kind object: a new kind, or a change to one.
func evaluateKind(s *store.Store, p *Plan, tenant, actor string, c Change, i int) error {
	path := fmt.Sprintf("changes[%d]", i)
	if c.Op != "put" {
		p.Rejections = append(p.Rejections, Rejection{"P0105", path, "retiring a kind is not supported in this prototype"})
		return nil
	}
	if tenant != SystemTenant {
		p.Rejections = append(p.Rejections, Rejection{"P0106", path,
			fmt.Sprintf("kinds are declared in the tenant %q in this prototype; %s cannot change one", SystemTenant, tenant)})
		return nil
	}
	if c.Name == "kind" {
		p.Rejections = append(p.Rejections, Rejection{"P0107", path,
			"the kind of kinds is the server's type system; it changes with the server version, not by a changeset"})
		return nil
	}
	b, _ := json.Marshal(c.Fields)
	var nw KindSchema
	if err := json.Unmarshal(b, &nw); err != nil {
		p.Rejections = append(p.Rejections, Rejection{"P0102", path + ".fields", "not a kind: " + err.Error()})
		return nil
	}
	for k := range c.Fields {
		if k != "class" && k != "fields" && k != "accept_from" {
			p.Rejections = append(p.Rejections, Rejection{"P0103", path + ".fields." + k, fmt.Sprintf("the kind of kinds has no field %q (a migration goes beside fields, not in them)", k)})
		}
	}
	nw.Migration = c.Migration
	kinds := map[string]bool{}
	all, err := s.Query(`kind='kind' AND class='declared' AND retired=0`)
	if err != nil {
		return err
	}
	for _, k := range all {
		kinds[k.Name] = true
	}
	if rej := metaValidate(&nw, kinds, c.Name); len(rej) > 0 {
		p.Rejections = append(p.Rejections, rej...)
		return nil
	}
	old, kobj, err := LoadKind(s, c.Name)
	if err != nil {
		return err
	}
	kp := &KindChangePlan{Kind: c.Name, ByTenant: map[string]int{}, Rewrites: []Rewrite{}, Untouched: []string{},
		OldShape: []OldShapeWriter{}, ReferringKinds: []string{}, CodeReaders: []string{}, Lossy: []string{}, Checks: []string{}}
	p.KindChange = kp
	nf, _ := json.Marshal(nw)
	if kobj == nil {
		kp.Compatibility, kp.ToRevision = "new", 1
		kp.OneEntry = "a new kind; no objects change"
		p.Diff = append(p.Diff, DiffItem{Op: "create", Kind: "kind", Name: c.Name, Fields: map[string]FieldDiff{}})
		p.Rows = append(p.Rows, store.Row{Op: "insert", ID: store.NewID(), Tenant: SystemTenant, Kind: "kind", Class: "declared",
			Name: c.Name, Revision: 1, Fields: nf, Writer: actor, KindRev: 1})
		return nil
	}
	if old.Class != nw.Class {
		p.Rejections = append(p.Rejections, Rejection{"P0108", path + ".fields.class", "a kind's class cannot change"})
		return nil
	}
	if kobj.Writer != actor && kobj.Writer != "system" {
		p.Rejections = append(p.Rejections, Rejection{"P0401", path,
			fmt.Sprintf("kind %s is written by %s, not %s", c.Name, kobj.Writer, actor)})
		return nil
	}
	newRev := kobj.Revision + 1
	kp.FromRevision, kp.ToRevision = kobj.Revision, newRev
	kp.FieldChanges = fieldChanges(old, &nw)
	kp.AcceptFrom = nw.AcceptFrom
	if c.Migration != nil {
		for _, st := range c.Migration.Steps {
			kp.Migration = append(kp.Migration, st.String())
		}
		kp.MigrationActor = fmt.Sprintf("migration:%s@%d", c.Name, newRev)
	}
	if nw.AcceptFrom != 0 && (nw.AcceptFrom < 1 || nw.AcceptFrom > newRev) {
		p.Rejections = append(p.Rejections, Rejection{"P0102", path + ".fields.accept_from", fmt.Sprintf("accept_from must be between 1 and %d", newRev)})
	}
	// Static check: types flow through the steps to the new kind.
	rej, notes := checkMigration(old, &nw, c.Migration)
	if len(rej) > 0 {
		if c.Migration == nil {
			kp.Compatibility = "incompatible"
			p.Rejections = append(p.Rejections, Rejection{"P0301", path, fmt.Sprintf("this change to kind %s is incompatible and carries no migration", c.Name)})
		} else {
			kp.Compatibility = "incompatible with migration"
		}
		p.Rejections = append(p.Rejections, rej...)
	} else if c.Migration == nil {
		kp.Compatibility = "compatible"
		kp.Checks = append(kp.Checks, "static: every old field keeps its type and every new field is optional or has a default, so no migration is needed")
	} else {
		kp.Compatibility = "incompatible with migration"
		kp.Checks = append(kp.Checks, "static: field types flow through every step to exactly the new kind's fields (total over every old shape)")
	}
	for _, n := range notes {
		kp.Checks = append(kp.Checks, n)
	}
	kp.Checks = append(kp.Checks, "deterministic: steps come from a closed set of built-in pure functions; no clock, no randomness, no reads of other objects")
	// Dynamic check: run on every current object of the kind, in every tenant that sees it.
	objs, err := s.Query(`kind=? AND class='declared' AND retired=0`, c.Name)
	if err != nil {
		return err
	}
	nOK := 0
	var newRefs []store.Ref
	for _, o := range objs {
		var cur map[string]json.RawMessage
		json.Unmarshal(o.Fields, &cur)
		next, lost := runMigration(c.Migration, cur)
		filled, vr, refs := validate(&nw, o.Tenant+"/"+o.Name, next)
		if len(vr) > 0 {
			for _, r := range vr {
				r.Code = "P0302"
				r.Message = fmt.Sprintf("after the change, %s %s in %s fails the new kind: %s", c.Name, o.Name, o.Tenant, r.Message)
				p.Rejections = append(p.Rejections, r)
			}
			continue
		}
		nOK++
		d := map[string]FieldDiff{}
		for k, v := range filled {
			if ov, ok := cur[k]; !ok || !jsonEqual(ov, v) {
				if !ok && nw.field(k) != nil && nw.field(k).Default != nil && jsonEqual(nw.field(k).Default, v) {
					if _, inNext := next[k]; !inNext {
						continue // a compatible default is filled when read; it alone does not rewrite
					}
				}
				d[k] = FieldDiff{Old: cur[k], New: v}
			}
		}
		for k, v := range cur {
			if _, ok := filled[k]; !ok {
				d[k] = FieldDiff{Old: v}
			}
		}
		for _, l := range lost {
			kp.Lossy = append(kp.Lossy, fmt.Sprintf("%s %s in %s: %s", c.Name, o.Name, o.Tenant, l))
		}
		if len(d) == 0 {
			kp.Untouched = append(kp.Untouched, o.Tenant+"/"+o.Name)
			continue
		}
		kp.ByTenant[o.Tenant]++
		kp.Rewrites = append(kp.Rewrites, Rewrite{Tenant: o.Tenant, Name: o.Name, ID: o.ID, Writer: o.Writer,
			FromRev: o.Revision, ToRev: o.Revision + 1, Fields: d, Lost: lost})
		b, _ := json.Marshal(filled)
		p.Rows = append(p.Rows, store.Row{Op: "update", ID: o.ID, Tenant: o.Tenant, Kind: c.Name, Class: "declared", Name: o.Name,
			Revision: o.Revision + 1, Fields: b, Writer: o.Writer, KindRev: newRev, InputKindRev: newRev,
			Actor: kp.MigrationActor, Cause: fmt.Sprintf("migration of kind %s from revision %d to %d", c.Name, kobj.Revision, newRev)})
		p.ClearRefs = append(p.ClearRefs, o.ID)
		for _, r := range refs {
			r.FromID = o.ID
			if t, _ := s.Declared(o.Tenant, r.TargetKind, r.TargetName); t != nil {
				tid := t.ID
				r.TargetID = &tid
			}
			newRefs = append(newRefs, r)
		}
		p.Diff = append(p.Diff, DiffItem{Op: "migrate", Kind: c.Name, Name: o.Tenant + "/" + o.Name, ID: o.ID, FromRevision: o.Revision, Fields: d})
	}
	p.RefRows = append(p.RefRows, newRefs...)
	kp.Checks = append(kp.Checks, fmt.Sprintf("dynamic: ran on all %d current %s objects; %d pass the new kind", len(objs), c.Name, nOK))
	// Writers whose last write used an older shape (ADR 0002: the plan lists every
	// source or client still writing the old shape). Migration rows are not writes.
	rows, err := s.DB.Query(`SELECT h.actor, h.input_kind_rev, h.log_index, h.tenant, h.name FROM history h
		JOIN (SELECT actor, max(log_index) li FROM history WHERE kind=? AND class='declared' AND actor NOT LIKE 'migration:%' GROUP BY actor) m
		ON m.actor=h.actor AND m.li=h.log_index WHERE h.kind=?`, c.Name, c.Name)
	if err != nil {
		return err
	}
	ow := map[string]*OldShapeWriter{}
	var order []string
	for rows.Next() {
		var a, t, n string
		var kr int
		var li int64
		rows.Scan(&a, &kr, &li, &t, &n)
		w, ok := ow[a]
		if !ok {
			w = &OldShapeWriter{Actor: a, KindRev: kr, LastIndex: li}
			ow[a] = w
			order = append(order, a)
		}
		w.Tenants = appendUniq(w.Tenants, t)
		w.Objects = appendUniq(w.Objects, n)
	}
	rows.Close()
	if kp.Compatibility != "compatible" {
		for _, a := range order {
			if ow[a].KindRev < newRev {
				kp.OldShape = append(kp.OldShape, *ow[a])
			}
		}
	}
	// Other kinds that refer to this one.
	for _, k := range all {
		var ks KindSchema
		json.Unmarshal(k.Fields, &ks)
		for _, f := range ks.Fields {
			if f.Type == "list<ref:"+c.Name+">" {
				kp.ReferringKinds = append(kp.ReferringKinds, k.Name+"."+f.Name)
			}
		}
	}
	// Built-in code that reads a field this change removes or retypes.
	for _, fc := range kp.FieldChanges {
		if fc[0] == '+' {
			continue
		}
		name := strings.Fields(fc[2:])[0]
		if r, ok := builtinReaders[c.Name][name]; ok {
			kp.CodeReaders = append(kp.CodeReaders, fmt.Sprintf("%s is read by the %s", name, r))
		}
	}
	nTen := len(kp.ByTenant)
	kp.OneEntry = fmt.Sprintf("the kind (revision %d -> %d) and %d objects in %d tenants change in one log entry", kobj.Revision, newRev, len(kp.Rewrites), nTen)
	p.Diff = append([]DiffItem{{Op: "update", Kind: "kind", Name: c.Name, ID: kobj.ID, FromRevision: kobj.Revision, Fields: map[string]FieldDiff{}}}, p.Diff...)
	p.Rows = append([]store.Row{{Op: "update", ID: kobj.ID, Tenant: SystemTenant, Kind: "kind", Class: "declared", Name: c.Name,
		Revision: newRev, Fields: nf, Writer: actor, KindRev: 1}}, p.Rows...)
	return nil
}

func appendUniq(xs []string, x string) []string {
	for _, y := range xs {
		if y == x {
			return xs
		}
	}
	return append(xs, x)
}
