package secrets

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Service is the secret commands and the read path for controllers, inside the server.
//
// A secret is a set of named fields; a one-value secret has the one field Value. A version
// covers every field, and version N is the Nth distinct set of fields. The store records each
// version's number, field names and who changed it, never a value and never a hash of one: a
// hash of a short value can be guessed offline by anyone who can read the store.
type Service struct {
	Store    store.Store
	Admit    *admission.Admitter
	Provider *File
	Budget   store.Budget
	// TestRemove is a test hook: a file of lines "NAME VERSION". A check of a secret of that
	// name first removes the listed version's value from the provider, as a person with the
	// sealed file and its key could by hand. The file provider holds its file in memory, so
	// a running server sees no other change to it.
	TestRemove string

	mu sync.Mutex // one secret command at a time, so two sets cannot take one version number
}

// OwnershipMAC is the MAC that keys the records controller's DNS ownership tokens (File.OwnershipMAC).
func (s *Service) OwnershipMAC(msg []byte) []byte { return s.Provider.OwnershipMAC(msg) }

// Value is the name of a one-value secret's field.
const Value = "value"

// Generated describes what `secret generate` makes: GeneratedLen characters drawn uniformly
// from alphabet by crypto/rand, about 190 bits.
const (
	GeneratedLen = 32
	alphabet     = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	Generated    = "32 characters from A-Z, a-z and 0-9"
)

// fieldName is a field's name: it is a file's name when a whole secret is delivered as a
// directory, so it holds no '/', and it holds no ',' (the store joins names with commas).
var fieldName = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_.-]{0,62}$`)

// ValidField says whether s can name a field.
func ValidField(s string) bool { return fieldName.MatchString(s) }

// SetRequest is `secret set`, `secret unset`, `secret generate` and `secret import`: the
// fields named change, and the rest carry forward into the new version.
type SetRequest struct {
	Tenant   string            `json:"tenant"`
	Name     string            `json:"name"`
	Set      map[string][]byte `json:"set,omitempty"`      // field -> value, every byte
	Unset    []string          `json:"unset,omitempty"`    // fields to remove
	Generate []string          `json:"generate,omitempty"` // fields the server makes a random value for
	Imported bool              `json:"imported,omitempty"` // from `secret import`
	// Stage writes the version and moves no workload; `secret roll` moves them later.
	Stage bool `json:"stage,omitempty"`
}

// FieldNote says what a command did, or would do, to one field. It never holds a value.
type FieldNote struct {
	Field  string `json:"field"`
	Action string `json:"action"` // set | generated | carried | removed
	Bytes  int    `json:"bytes,omitempty"`
}

// Reply is what a secret command that writes answers. It never holds a value. When the plan
// has rejections, it holds the plan and nothing else.
type Reply struct {
	Tenant  string            `json:"tenant"`
	Secret  string            `json:"secret"`
	Plan    admission.Plan    `json:"plan"`
	Changed bool              `json:"changed"`
	Version int64             `json:"version"` // the version the fields are, or would be
	Fields  []FieldNote       `json:"fields"`
	Staged  bool              `json:"staged,omitempty"`
	Result  *admission.Result `json:"result,omitempty"`
}

// ErrRefused is a secret command the server refuses for what it is, with its code in the text.
var ErrRefused = errors.New("refused")

func refused(code, format string, a ...any) error {
	return fmt.Errorf("%w: error[%s] %s", ErrRefused, code, fmt.Sprintf(format, a...))
}

// Refusal codes of the secret commands.
const (
	CodeAgentReveal = "S0403" // an agent asked for a value
	CodeInUse       = "S0404" // a destroy of a version something runs (admission's P0506 says who)
	CodeGone        = "S0405" // the version has no value: destroyed, or the provider lacks it
	CodeBadRequest  = "S0406" // the request does not name what it needs
)

// current is a secret as the store has it.
type current struct {
	tenant   store.Tenant
	exists   bool
	obj      store.Object
	writer   string // the secret's writer, as ActorName shows it
	own      string // the controller it belongs to, by who made it or by its name; "" for an ordinary secret
	latest   int64
	versions []view.SecretVersion
}

func (c current) version(n int64) (view.SecretVersion, bool) {
	for _, x := range c.versions {
		if x.N == n {
			return x, true
		}
	}
	return view.SecretVersion{}, false
}

func (s *Service) current(ctx context.Context, tenant, name string) (current, error) {
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return current{}, err
	}
	defer v.Close()
	return readCurrent(v, tenant, name)
}

func readCurrent(v store.View, tenant, name string) (current, error) {
	t, err := v.Tenant(tenant)
	if err != nil {
		return current{}, fmt.Errorf("tenant %s: %w", tenant, err)
	}
	c := current{tenant: t, versions: []view.SecretVersion{}}
	kr, err := v.Kind(t.ID, "secret")
	if err != nil {
		return current{}, err
	}
	o, err := v.Object(t.ID, kr.Kind, name)
	if errors.Is(err, store.ErrNotFound) {
		return c, nil
	}
	if err != nil {
		return current{}, err
	}
	okr, err := v.KindRev(o.KindRev)
	if err != nil {
		return current{}, err
	}
	c.exists, c.obj = true, o
	c.writer = strings.TrimSuffix(v.ActorName(o.Writer), " (retired)")
	c.own = view.Own(v, t.ID == t.Parent, name, &o)
	c.latest, c.versions = view.SecretVersions(okr, o)
	return c, nil
}

func changeset(name string, latest int64, versions []view.SecretVersion) admission.Changeset {
	v, _ := json.Marshal(latest)
	vs, _ := json.Marshal(versions)
	return admission.Changeset{Changes: []admission.Change{{Op: "put", Kind: "secret", Name: name,
		Fields: map[string]json.RawMessage{"version": v, "versions": vs}}}}
}

func who(p authz.Principal) (by, agent string) {
	by = p.WriterID().String()
	if p.Controller != "" {
		by = p.Controller // a controller's actor identity is resolved at apply
	}
	if a := p.AgentID(); !a.IsZero() {
		agent = a.String()
	}
	return by, agent
}

func now() string { return time.Now().UTC().Format(time.RFC3339) }

// Set plans, and unless planOnly applies, a new version of a secret: the fields in r change
// and the rest carry forward. Unless r.Stage, the same changeset moves every workload that
// runs the secret and holds no version, and the plan says what that does to its instances.
// Fields that are all as they were write nothing.
//
// The new fields reach the provider before the store names their version, so the store never
// names a version the provider lacks; a set whose changeset then fails leaves a version
// nothing names, which the next set replaces.
func (s *Service) Set(ctx context.Context, p authz.Principal, r SetRequest, planOnly bool) (Reply, error) {
	rep := Reply{Tenant: r.Tenant, Secret: r.Name, Fields: []FieldNote{}}
	named := map[string]string{}
	name := func(f, how string) error {
		if !ValidField(f) {
			return refused(CodeBadRequest, "%q is not a field's name (letters, digits, '_', '.' and '-', starting with a letter or '_', at most 63)", f)
		}
		if other, dup := named[f]; dup {
			return refused(CodeBadRequest, "field %s is named twice (%s and %s)", f, other, how)
		}
		named[f] = how
		return nil
	}
	total := 0
	for f, b := range r.Set {
		if err := name(f, "set"); err != nil {
			return rep, err
		}
		if len(b) == 0 {
			return rep, refused(CodeBadRequest, "the value of field %s is empty; to remove a field: nextgen secret unset %s %s", f, r.Name, f)
		}
		if len(b) > MaxValue {
			return rep, refused(CodeBadRequest, "the value of field %s is %d bytes; a field holds at most %d", f, len(b), MaxValue)
		}
		total += len(b)
	}
	for _, f := range r.Unset {
		if err := name(f, "unset"); err != nil {
			return rep, err
		}
	}
	for _, f := range r.Generate {
		if err := name(f, "generate"); err != nil {
			return rep, err
		}
	}
	if len(named) == 0 {
		return rep, refused(CodeBadRequest, "no field is named")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.current(ctx, r.Tenant, r.Name)
	if err != nil {
		return rep, err
	}
	return s.setLocked(ctx, p, r, planOnly, rep, named, total, cur)
}

// setLocked is Set once the request is checked and the secret read, with s.mu held: adopt
// reads the secret, refuses one that exists, and writes it under the one lock.
func (s *Service) setLocked(ctx context.Context, p authz.Principal, r SetRequest, planOnly bool, rep Reply, named map[string]string, total int, cur current) (Reply, error) {
	var err error
	had := []string{}
	if last, ok := cur.version(cur.latest); ok {
		had = last.FieldNames()
	}
	fields := map[string]bool{}
	for _, f := range had {
		fields[f] = true
	}
	for _, f := range r.Unset {
		if !fields[f] {
			return rep, refused(CodeBadRequest, "secret %s has no field %s to unset; its fields: %s", r.Name, f, strings.Join(had, ", "))
		}
		delete(fields, f)
	}
	for f := range r.Set {
		fields[f] = true
	}
	for _, f := range r.Generate {
		fields[f] = true
	}
	names := make([]string, 0, len(fields))
	for f := range fields {
		names = append(names, f)
	}
	slices.Sort(names)
	switch {
	case len(names) == 0:
		return rep, refused(CodeBadRequest, "a secret has at least one field; unsetting %s would leave none", strings.Join(r.Unset, ", "))
	case len(names) > MaxFields:
		return rep, refused(CodeBadRequest, "%d fields; a secret has at most %d", len(names), MaxFields)
	}
	how := "set"
	switch {
	case len(r.Generate) > 0:
		how = "generated"
	case r.Imported:
		how = "imported"
	}
	by, agent := who(p)
	next := cur.latest + 1
	versions := append(slices.Clone(cur.versions), view.SecretVersion{N: next, By: by, Agent: agent, At: now(), How: how, Fields: view.JoinFields(names)})
	cs := changeset(r.Name, next, versions)
	if !r.Stage {
		cs.Roll = &admission.Roll{Secret: r.Name, To: next}
	}
	sp := p
	sp.SecretSet = true
	// The plan of a new version runs first, and a rejected plan answers before any value is
	// read. Nothing below compares a value offered with the value held: every set is a new
	// version, also of the same bytes. A reply that said "unchanged" would let whoever may set
	// the secret, an agent included, confirm guesses of its value through plan, which leaves
	// no record.
	pl, err := s.Admit.Plan(ctx, sp, admission.PlanRequest{Tenant: r.Tenant, Changeset: cs})
	if err != nil {
		return rep, err
	}
	rep.Plan = pl
	if len(pl.Rejections) > 0 {
		return rep, nil
	}
	// The latest version's values, to carry forward the fields this set does not name. A
	// latest version with no value, destroyed or lost with the sealed file, carries nothing.
	var old map[string][]byte
	if cur.latest > 0 {
		old, err = s.Provider.Get(cur.tenant.ID, r.Name, cur.latest)
		if err != nil && !errors.Is(err, ErrNoVersion) {
			return rep, err
		}
	}
	defer clearAll(old)
	merged := map[string][]byte{}
	var lost []string
	for _, f := range names {
		switch b, set := r.Set[f]; {
		case set:
			merged[f] = b
			rep.Fields = append(rep.Fields, FieldNote{Field: f, Action: "set", Bytes: len(b)})
		case named[f] == "generate":
			rep.Fields = append(rep.Fields, FieldNote{Field: f, Action: "generated", Bytes: GeneratedLen})
		default:
			o, ok := old[f]
			if !ok {
				lost = append(lost, f)
				continue
			}
			merged[f] = o
			total += len(o)
			rep.Fields = append(rep.Fields, FieldNote{Field: f, Action: "carried"})
		}
	}
	for _, f := range r.Unset {
		rep.Fields = append(rep.Fields, FieldNote{Field: f, Action: "removed"})
	}
	if len(lost) > 0 {
		return Reply{Tenant: r.Tenant, Secret: r.Name, Fields: []FieldNote{}}, refused(CodeGone,
			"secret %s version %d has no value (it was destroyed, or the provider lost it), so its fields %s cannot be carried forward: set them too, or unset them",
			r.Name, cur.latest, strings.Join(lost, ", "))
	}
	if total > MaxVersion {
		return Reply{Tenant: r.Tenant, Secret: r.Name, Fields: []FieldNote{}}, refused(CodeBadRequest,
			"the fields hold %d bytes together; a version holds at most %d", total, MaxVersion)
	}
	rep.Changed, rep.Version, rep.Staged = true, next, r.Stage
	if planOnly {
		return rep, nil
	}
	for _, f := range r.Generate {
		g, err := generate()
		if err != nil {
			return rep, err
		}
		merged[f] = g
		defer clear(g)
	}
	// The sealed map of tenants learns this tenant's path, kept by the same write as the value
	// (plans/recoverable.md, A2).
	s.Provider.mu.Lock()
	s.Provider.noteTenant(cur.tenant.ID, cur.tenant.Path)
	s.Provider.mu.Unlock()
	if err := s.Provider.Put(cur.tenant.ID, r.Name, next, merged); err != nil {
		return rep, err
	}
	res, err := s.Admit.Apply(ctx, sp, admission.ApplyRequest{Tenant: r.Tenant, RequestID: ident.New(), Changeset: &cs})
	if err != nil {
		return rep, err
	}
	rep.Result = &res
	return rep, nil
}

// generate makes one random value: GeneratedLen characters, each drawn uniformly from
// alphabet by rejection, so no character is likelier than another.
func generate() ([]byte, error) {
	out := make([]byte, 0, GeneratedLen)
	buf := make([]byte, 64)
	limit := byte(256 - 256%len(alphabet))
	for len(out) < GeneratedLen {
		if _, err := rand.Read(buf); err != nil {
			return nil, err
		}
		for _, b := range buf {
			if b < limit && len(out) < GeneratedLen {
				out = append(out, alphabet[int(b)%len(alphabet)])
			}
		}
	}
	clear(buf)
	return out, nil
}

func clearAll(m map[string][]byte) {
	for _, b := range m {
		clear(b)
	}
}

// Roll moves every workload that runs the secret, and holds no version, to its latest
// version: what `secret set --stage` left undone. It writes no value.
func (s *Service) Roll(ctx context.Context, p authz.Principal, tenant, name string, planOnly bool) (Reply, error) {
	rep := Reply{Tenant: tenant, Secret: name, Fields: []FieldNote{}}
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.current(ctx, tenant, name)
	if err != nil {
		return rep, err
	}
	if !cur.exists {
		return rep, fmt.Errorf("no secret %s in tenant %s: %w", name, tenant, store.ErrNotFound)
	}
	rep.Version = cur.latest
	sp := p
	sp.SecretSet = true
	cs := admission.Changeset{Changes: []admission.Change{}, Roll: &admission.Roll{Secret: name, To: cur.latest}}
	if rep.Plan, err = s.Admit.Plan(ctx, sp, admission.PlanRequest{Tenant: tenant, Changeset: cs}); err != nil {
		return rep, err
	}
	rep.Changed = rep.Plan.Secret != nil && len(rep.Plan.Secret.Moves) > 0
	if planOnly || len(rep.Plan.Rejections) > 0 || !rep.Changed {
		return rep, nil
	}
	res, err := s.Admit.Apply(ctx, sp, admission.ApplyRequest{Tenant: tenant, RequestID: ident.New(), Changeset: &cs})
	if err != nil {
		return rep, err
	}
	rep.Result = &res
	return rep, nil
}

// Destroy removes one version's value. The store records when and by whom first, in a
// changeset that admission refuses while anything runs the version (P0506); then the value
// leaves the provider. A crash between the two leaves a value the store calls destroyed, and
// Sweep, which the secrets controller runs at start and every 10 s, removes it.
func (s *Service) Destroy(ctx context.Context, p authz.Principal, tenant, name string, n int64, planOnly bool) (Reply, error) {
	rep := Reply{Tenant: tenant, Secret: name, Version: n, Fields: []FieldNote{}}
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.current(ctx, tenant, name)
	if err != nil {
		return rep, err
	}
	ver, ok := cur.version(n)
	switch {
	case !cur.exists:
		return rep, fmt.Errorf("no secret %s in tenant %s: %w", name, tenant, store.ErrNotFound)
	case !ok:
		return rep, refused(CodeBadRequest, "secret %s has no version %d; its latest is %d", name, n, cur.latest)
	case ver.DestroyedAt != "":
		return rep, refused(CodeGone, "the value of secret %s version %d was already destroyed at %s", name, n, ver.DestroyedAt)
	}
	by, _ := who(p)
	versions := slices.Clone(cur.versions)
	for i := range versions {
		if versions[i].N == n {
			versions[i].DestroyedAt, versions[i].DestroyedBy = now(), by
		}
	}
	sp := p
	sp.SecretSet = true
	cs := changeset(name, cur.latest, versions)
	if rep.Plan, err = s.Admit.Plan(ctx, sp, admission.PlanRequest{Tenant: tenant, Changeset: cs}); err != nil {
		return rep, err
	}
	rep.Changed = len(rep.Plan.Rejections) == 0
	if planOnly || !rep.Changed {
		return rep, nil
	}
	res, err := s.Admit.Apply(ctx, sp, admission.ApplyRequest{Tenant: tenant, RequestID: ident.New(), Changeset: &cs})
	if err != nil {
		return rep, err
	}
	rep.Result = &res
	if err := s.Provider.Destroy(cur.tenant.ID, name, n); err != nil {
		return rep, fmt.Errorf("secret %s version %d is recorded as destroyed, but its value is still in the provider's file: %v; the server tries again every 10 s", name, n, err)
	}
	return rep, nil
}

// Revealed is `secret reveal`'s answer: the one reply that holds a value.
type Revealed struct {
	Tenant  string `json:"tenant"`
	Secret  string `json:"secret"`
	Field   string `json:"field"`
	Version int64  `json:"version"`
	Value   []byte `json:"value"`
}

// Reveal gives one field's value to a person. An agent is refused: the server never shows an
// agent a value (design.md, principle 3's one exception). The reveal is recorded on the
// version, with who and when, in a changeset, before the value is returned; if it cannot be
// recorded, no value is returned.
//
// What the server can tell: a token enrolled as an agent's is an agent. An agent that holds
// its person's own token is that person to the server; nothing here detects it.
func (s *Service) Reveal(ctx context.Context, p authz.Principal, tenant, name, field string, n int64) (Revealed, error) {
	out := Revealed{Tenant: tenant, Secret: name}
	if p.Agent != "" {
		return out, refused(CodeAgentReveal, "agents are not shown secret values (%s). Ask a person to run this, or set a new value with nextgen secret set or nextgen secret generate", p.Actor())
	}
	if p.Person == "" {
		return out, refused(CodeAgentReveal, "only a person is shown a secret's value, not %s", p.Actor())
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.current(ctx, tenant, name)
	if err != nil {
		return out, err
	}
	if !cur.exists {
		return out, fmt.Errorf("no secret %s in tenant %s: %w", name, tenant, store.ErrNotFound)
	}
	if cur.own != "" && cur.writer == cur.own {
		return out, refused(admission.CodeOwnSecret, "secret %s is the control plane's own, made by %s: its value is shown to nobody", name, cur.own)
	}
	if n == 0 {
		n = cur.latest
	}
	ver, ok := cur.version(n)
	switch {
	case !ok:
		return out, refused(CodeBadRequest, "secret %s has no version %d; its latest is %d", name, n, cur.latest)
	case ver.DestroyedAt != "":
		return out, refused(CodeGone, "the value of secret %s version %d was destroyed at %s", name, n, ver.DestroyedAt)
	}
	if field == "" {
		if fs := ver.FieldNames(); len(fs) == 1 {
			field = fs[0]
		} else {
			return out, refused(CodeBadRequest, "secret %s has %d fields; name one: %s", name, len(fs), strings.Join(fs, ", "))
		}
	}
	if !ver.Has(field) {
		return out, refused(CodeBadRequest, "secret %s version %d has no field %s; its fields: %s", name, n, field, strings.Join(ver.FieldNames(), ", "))
	}
	vals, err := s.Provider.Get(cur.tenant.ID, name, n)
	if errors.Is(err, ErrNoVersion) {
		return out, refused(CodeGone, "the provider holds no value for secret %s version %d", name, n)
	}
	if err != nil {
		return out, err
	}
	val := bytes.Clone(vals[field])
	clearAll(vals)
	by, _ := who(p)
	versions := slices.Clone(cur.versions)
	for i := range versions {
		if versions[i].N == n {
			// To the nanosecond, so each reveal is its own changeset in the log.
			versions[i].RevealedAt, versions[i].RevealedBy = time.Now().UTC().Format(time.RFC3339Nano), by
		}
	}
	sp := p
	sp.SecretSet = true
	cs := changeset(name, cur.latest, versions)
	res, err := s.Admit.Apply(ctx, sp, admission.ApplyRequest{Tenant: tenant, RequestID: ident.New(), Changeset: &cs})
	if err != nil {
		clear(val)
		return out, fmt.Errorf("the reveal could not be recorded, so no value is shown: %w", err)
	}
	// A value is shown only against a committed changeset that records the reveal.
	if res.Changeset.IsZero() || res.Unchanged {
		clear(val)
		return out, errors.New("the reveal was not recorded as a changeset, so no value is shown")
	}
	out.Field, out.Version, out.Value = field, n, val
	return out, nil
}

// Read gives the latest version of a one-value secret and its value: the read path for
// controllers inside the server. Nothing outside the server calls it.
func (s *Service) Read(ctx context.Context, tenant, name string) ([]byte, int64, error) {
	cur, err := s.current(ctx, tenant, name)
	if err != nil {
		return nil, 0, err
	}
	if cur.latest == 0 {
		return nil, 0, fmt.Errorf("no secret %s in tenant %s: %w", name, tenant, store.ErrNotFound)
	}
	b, err := s.field(cur, name, cur.latest, Value)
	return b, cur.latest, err
}

// ReadVersion gives version n of a one-value secret in tenant (a path): for a reader with a
// recorded version, such as a certificate that names its key's.
func (s *Service) ReadVersion(ctx context.Context, tenant, name string, n int64) ([]byte, error) {
	cur, err := s.current(ctx, tenant, name)
	if err != nil {
		return nil, err
	}
	return s.field(cur, name, n, Value)
}

// ReadFields gives every field of version n: what a node is sent for an instance that runs
// it. A destroyed version, or one the provider lacks, is an error that names it and holds no
// value.
func (s *Service) ReadFields(ctx context.Context, tenant, name string, n int64) (map[string][]byte, error) {
	cur, err := s.current(ctx, tenant, name)
	if err != nil {
		return nil, err
	}
	ver, ok := cur.version(n)
	switch {
	case !ok:
		return nil, fmt.Errorf("no version %d of secret %s in tenant %s: %w", n, name, tenant, store.ErrNotFound)
	case ver.DestroyedAt != "":
		return nil, fmt.Errorf("the value of secret %s version %d was destroyed at %s", name, n, ver.DestroyedAt)
	}
	return s.Provider.Get(cur.tenant.ID, name, n)
}

func (s *Service) field(cur current, name string, n int64, field string) ([]byte, error) {
	// A secret under a controller's reserved name is read only when that controller made it:
	// the control plane never uses a key someone else chose.
	if reserved := derive.ReservedSecret(name); reserved != "" && cur.tenant.ID == cur.tenant.Parent && cur.exists && cur.writer != reserved {
		return nil, fmt.Errorf("secret %s in the root tenant was not made by %s (its writer is %s), so it is not used; destroy its versions, each with nextgen secret destroy %s --version N --tenant root, and %s makes its own",
			name, reserved, cur.writer, name, reserved)
	}
	ver, ok := cur.version(n)
	switch {
	case !ok:
		return nil, fmt.Errorf("no version %d of secret %s: %w", n, name, store.ErrNotFound)
	case ver.DestroyedAt != "":
		return nil, fmt.Errorf("the value of secret %s version %d was destroyed at %s", name, n, ver.DestroyedAt)
	}
	vals, err := s.Provider.Get(cur.tenant.ID, name, n)
	if err != nil {
		return nil, err
	}
	b, ok := vals[field]
	if !ok {
		clearAll(vals)
		return nil, fmt.Errorf("secret %s version %d has no field %s; its fields: %s", name, n, field, strings.Join(ver.FieldNames(), ", "))
	}
	out := bytes.Clone(b)
	clearAll(vals)
	return out, nil
}

// Write sets a one-value secret for a controller inside the server, and gives the version
// that holds value: the controllers' write path. An unchanged value keeps its version.
func (s *Service) Write(ctx context.Context, p authz.Principal, tenant, name string, value []byte) (int64, error) {
	r, err := s.Set(ctx, p, SetRequest{Tenant: tenant, Name: name, Set: map[string][]byte{Value: value}}, false)
	if err != nil {
		return 0, err
	}
	if len(r.Plan.Rejections) > 0 {
		return 0, fmt.Errorf("secret %s refused: %s", name, r.Plan.Rejections[0].Code+" "+r.Plan.Rejections[0].Message)
	}
	return r.Version, nil
}

// CanWrite says why Write would refuse the controller this secret, by a plan that writes
// nothing; nil when it would not.
func (s *Service) CanWrite(ctx context.Context, p authz.Principal, tenant, name string) error {
	r, err := s.Set(ctx, p, SetRequest{Tenant: tenant, Name: name, Set: map[string][]byte{Value: []byte("-")}}, true)
	if err != nil {
		return err
	}
	if len(r.Plan.Rejections) > 0 {
		return fmt.Errorf("secret %s refused: %s", name, r.Plan.Rejections[0].Code+" "+r.Plan.Rejections[0].Message)
	}
	return nil
}

// each calls f for every live secret in every tenant.
func (s *Service) each(ctx context.Context, f func(t store.Tenant, o store.Object, latest int64, versions []view.SecretVersion)) error {
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	ts, err := view.Tenants(v, k)
	if err != nil {
		return err
	}
	for _, t := range ts {
		kr, err := v.Kind(t.ID, "secret")
		if err != nil {
			continue
		}
		var after store.Position
		for {
			os, nextPos, err := v.List(t.ID, kr.Kind, after, 0)
			if err != nil {
				return err
			}
			for _, o := range os {
				if o.State != store.Live {
					continue
				}
				okr, err := v.KindRev(o.KindRev)
				if err != nil {
					return err
				}
				latest, versions := view.SecretVersions(okr, o)
				f(t, o, latest, versions)
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	return nil
}

// Check asks the provider about one secret's versions, as the store names them, and lists
// those it lacks: the state after a store is restored without its sealed file, or with an
// older one. A destroyed version is not missing. It also sweeps: a version the store records
// as destroyed whose value the provider still holds, as after a crash inside Destroy, is
// removed. It reads no value. The secrets controller calls it for one secret at a time
// (plans/controllers.md, slice 5).
func (s *Service) Check(tenant ident.ID, name string, versions []view.SecretVersion) ([]int64, error) {
	var out []int64
	var sweepErr error
	if s.TestRemove != "" {
		// The test hook: each line "NAME VERSION" of the file that names this secret has its
		// value removed from the provider now, whatever the tenant.
		b, _ := os.ReadFile(s.TestRemove)
		for _, line := range strings.Split(string(b), "\n") {
			if f := strings.Fields(line); len(f) == 2 && f[0] == name {
				if n, err := strconv.ParseInt(f[1], 10, 64); err == nil {
					s.Provider.Destroy(tenant, name, n)
				}
			}
		}
	}
	for _, x := range versions {
		has := s.Provider.Has(tenant, name, x.N)
		switch {
		case x.DestroyedAt != "" && has:
			if err := s.Provider.Destroy(tenant, name, x.N); err != nil {
				sweepErr = err
			}
		case x.DestroyedAt == "" && !has:
			out = append(out, x.N)
		}
	}
	return out, sweepErr
}
