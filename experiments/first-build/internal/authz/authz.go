// Package authz holds principals, bearer tokens and the authorization hook, which reads grant
// objects from the store: an actor, a tenant and a role, admin or node (ADR 0022).
package authz

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// Principal is who sent a request. The names are for display and messages; the identities are
// actor objects in the store, and only they are stored (foundation slice 1).
type Principal struct {
	Person     string // the writer of what the person or their agent writes
	Agent      string // an agent acting for Person; recorded as the actor
	Controller string // stage 2: a controller acting for itself, "controller:instances"
	Node       string // stage 2: a node agent; its token names the node, not the agent
	Release    bool   // the release's own actor: the seed and enrolment
	// SecretSet marks a write from `secret set` inside the server, the only path that writes
	// a secret object (internal/secrets). No token carries it.
	SecretSet bool
	// SignInAdmit marks a write from `sign-in admit` or `sign-in end` inside the server, the
	// only paths that write a sign_in object (P0408). No token carries it.
	SignInAdmit bool
	Roles       []string
	// Tenant is where a token's roles hold, as a path: "" or "root" for the root tenant. Below
	// the root it binds the token itself, whatever other grants its actor holds: a request
	// made with it may only read that tenant and the tenants below it, through the routes that
	// check a read's scope (Scope), and never a secret object (plans/stage3.md, slice 2 and
	// "Verification and fix: slice 2"); and it may write there, while its actor holds admin
	// there, through plan, apply, approve and the secret commands (Check; plans/two-tenants.md,
	// slice G1). Authorize refuses it everything else.
	Tenant string
	// Expires is when the token's line expires; zero, never (plans/two-tenants.md, decision
	// 9). From then on Authorize and Scope refuse the token, the file no longer Has it, and
	// enrolment takes its line's roles away.
	Expires time.Time
	// EnrolBy is, on a node's line, when a first enrolment must happen by; zero, none
	// (plans/second-node.md, decision 2). Past it, the line opens no session for a node that
	// has no recorded key (internal/api, connect); a node enrolled by then keeps its sessions,
	// so the line itself never expires. A person's or an agent's line has none.
	EnrolBy time.Time

	ID       ident.ID // the actor: the agent if there is one, else the person, node or controller
	PersonID ident.ID // an agent's person; zero otherwise
}

// Writer is assumed choice 3, in one place: when an agent acts for a person, the person is the
// writer. To overturn it, return the agent here. Groups as writers are not built.
func (p Principal) Writer() string {
	if p.Controller != "" {
		return p.Controller
	}
	if p.Release {
		return "release"
	}
	return p.Person
}

// WriterID is the writer's identity, by the same rule as Writer.
func (p Principal) WriterID() ident.ID {
	if p.Agent != "" && !p.PersonID.IsZero() {
		return p.PersonID
	}
	return p.ID
}

// AgentID is the agent's identity when an agent acts for a person, else zero.
func (p Principal) AgentID() ident.ID {
	if p.Agent != "" {
		return p.ID
	}
	return ident.ID{}
}

// Actor names who sent the request: "owner", "owner via agent-a", "controller:instances" or
// "node:fake-a". Request IDs are scoped to it. The string is unambiguous because ValidName
// refuses spaces and colons in every name a token holds, so only the release's controllers and
// node principals carry a colon, each with its own prefix.
func (p Principal) Actor() string {
	switch {
	case p.Release:
		return "release"
	case p.Controller != "":
		// Every controller's scope starts "controller:", whatever name it was built with, so it
		// cannot equal a person's or an agent's scope: their names cannot hold a colon.
		return "controller:" + strings.TrimPrefix(p.Controller, "controller:")
	case p.Node != "":
		return "node:" + p.Node
	case p.Agent != "":
		return p.Person + " via " + p.Agent
	}
	return p.Person
}

// principalName is a person's, agent's or controller's name: lower-case letters, digits, '.', '_'
// and '-', starting with a letter or digit, at most 63. No spaces, so "a via b" can only be an
// agent b acting for a.
var principalName = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,62}$`)

// ValidName checks the names a principal is made of.
func (p Principal) ValidName() error {
	for _, n := range []struct{ what, v string }{{"person", p.Person}, {"agent", p.Agent}, {"node", p.Node}} {
		if n.v != "" && !principalName.MatchString(n.v) {
			return fmt.Errorf("%s %q is not a name (lower-case letters, digits, '.', '_' and '-', at most 63)", n.what, n.v)
		}
	}
	return nil
}

// ExpiredBy says whether the token's line has expired by now.
func (p Principal) ExpiredBy(now time.Time) bool {
	return !p.Expires.IsZero() && !now.Before(p.Expires)
}

// EnrolByPassed says whether the line's enrol-by time is set and has passed by now.
func (p Principal) EnrolByPassed(now time.Time) bool {
	return !p.EnrolBy.IsZero() && !now.Before(p.EnrolBy)
}

// ShowTime is how a line's added and expires times are shown: to the millisecond, in UTC.
const ShowTime = "2006-01-02T15:04:05.000Z07:00"

// ErrExpired is the refusal of a token whose line has expired, code A0100: the token is not
// accepted, as one the file does not hold is not.
var ErrExpired = errors.New("A0100")

// expiredErr is the refusal of p, whose line has expired.
func expiredErr(p Principal) error {
	who := "--person " + p.Person
	if p.Agent != "" {
		who += " --agent " + p.Agent
	}
	return fmt.Errorf("error[%w] the token's line for %s expired at %s, so the token is refused, and what was open with it has ended\n"+
		"  help: on the control plane's machine, `nextgen token list --file TOKENS` shows each line and when it expires. Make a new token with `nextgen token add --file TOKENS %s --role ROLE` (it expires in 90 days unless --expires says otherwise), and remove the old line with `nextgen token remove --file TOKENS --hash PREFIX`",
		ErrExpired, p.Actor(), p.Expires.UTC().Format(ShowTime), who)
}

// Below says whether the token's line holds below the root: such a token is limited to its
// tenant and the tenants below it (Tenant).
func (p Principal) Below() bool { return p.Tenant != "" && p.Tenant != "root" }

type Op string

const (
	Read    Op = "read"
	Plan    Op = "plan"
	Apply   Op = "apply"
	Approve Op = "approve"
	Admin   Op = "admin"
	// Node is opening a session as a node agent: the role node, for its own node only. The
	// session checks that the Hello names the token's node.
	Node Op = "node"
)

type Request struct {
	Principal Principal
	Tenant    string
	Op        Op
}

// Authorizer is the authorization hook. Policy comes later; Grants is all there is now.
type Authorizer interface {
	Authorize(ctx context.Context, r Request) error
}

// ErrDenied is the hook's refusal, code A0101.
var ErrDenied = errors.New("A0101")

// GrantReader reads an actor's live grants, each with its tenant's path. The store's view
// satisfies it through an adapter in the server (admission.GrantsOf), so authz imports no
// store.
type GrantReader interface {
	GrantsOf(ctx context.Context, actor ident.ID) ([]Grant, error)
}

// Grants reads grant objects from the live store at each request. Admin on the root tenant
// may do everything but open a node's session; node may open its own node's session (the
// session checks the Hello names the token's node). Below the root, a token whose actor holds
// admin on its line's tenant may plan, apply, approve and use the secret commands that write
// there and below (Check; plans/two-tenants.md, slice G1). It reads through Scope only: the
// routes that read and are not scoped stay the root's.
type Grants struct{ Store GrantReader }

func (g Grants) Authorize(ctx context.Context, r Request) error {
	if r.Principal.ExpiredBy(time.Now()) {
		return expiredErr(r.Principal)
	}
	if r.Principal.Below() && r.Op != Plan && r.Op != Apply && r.Op != Approve {
		// The token's own line limits it, so an actor that also holds a grant on the root
		// gains nothing through this token: it reads through Scope, and writes through Check.
		// The reads named are the commands of the routes that check a read's scope
		// (internal/api, server.go, authAs with scoped true).
		return fmt.Errorf("error[%w] %s may not %s: this token holds on %s, below the root, so it may only read that tenant and the tenants below it, through get, list, history, diff, types, referrers, usage, changesets, decisions, subscribe, view workload, explain, logs, what-if and the secret lists; it writes there through plan, apply, approve and the secret commands but adopt", ErrDenied, r.Principal.Actor(), r.Op, r.Principal.Tenant)
	}
	held, err := g.Store.GrantsOf(ctx, r.Principal.ID)
	if err != nil {
		return err
	}
	if r.Op == Node {
		if r.Principal.Node != "" && hasRoot(held, "node") {
			return nil
		}
		return fmt.Errorf("error[%w] %s may not open a node's session: it has no grant of the role node", ErrDenied, r.Principal.Actor())
	}
	return Check(r.Principal, held, r.Tenant, r.Op)
}

// Scope is where a token may read through the routes that check a read's scope (the API's
// object, objects, history and diff routes). A token whose line holds on the root reads all
// if its actor is admin on the root, else nothing. A token whose line holds below the root
// reads Path and the tenants below it, and only while its actor holds admin on Path (in
// Tenants, its admin grants): the scope is the token's, not the actor's. A node holds none.
// It gives no other read: every other route that reads needs admin on the root, and no secret
// object is read through it.
type Scope struct {
	All     bool
	Tenants []ident.ID
	Path    string // the token line's tenant, below the root
}

// Scoper is an Authorizer that also gives a read's scope (Grants is one).
type Scoper interface {
	Scope(ctx context.Context, p Principal) (Scope, error)
}

// Scope reads the actor's live grants. Below the root, Tenants are the tenants of the grants
// whose role allows a read (roleOps).
func (g Grants) Scope(ctx context.Context, p Principal) (Scope, error) {
	if p.ExpiredBy(time.Now()) {
		return Scope{}, nil
	}
	held, err := g.Store.GrantsOf(ctx, p.ID)
	if err != nil {
		return Scope{}, err
	}
	switch {
	case p.Node != "":
		return Scope{}, nil
	case p.Below():
		var ts []ident.ID
		for _, x := range held {
			if Allows(x.Role, Read) {
				ts = append(ts, x.Tenant)
			}
		}
		return Scope{Tenants: ts, Path: p.Tenant}, nil
	case hasRoot(held, "admin"):
		return Scope{All: true}, nil
	}
	return Scope{}, nil
}

// Meter is the metering hook: a counter in stage 1, budgets later.
type Meter interface {
	Write(tenant ident.ID, rows, bytes int)
}

// tokenLine is one line of the token file: the token's SHA-256, its actor's identity, type
// and name, an agent's person by name and identity, and the roles enrolment grants it.
type tokenLine struct {
	SHA256 string   `json:"sha256"`
	ID     ident.ID `json:"id"`
	Type   string   `json:"type"` // person, agent or node
	Name   string   `json:"name"`
	Person string   `json:"person,omitempty"` // an agent's person
	For    ident.ID `json:"for,omitzero"`     // an agent's person's identity
	Roles  []string `json:"roles"`
	// Tenant is where the roles hold, as a path; "" is the root tenant (Principal.Tenant).
	Tenant string `json:"tenant,omitempty"`
	// Added is when token add wrote the line, RFC 3339 in UTC with nine digits of a second
	// (AddedLayout). A line from an older build carries whole seconds, and one from before
	// the field has none.
	Added string `json:"added,omitempty"`
	// Expires is when the line stops standing, in AddedLayout; none, never. A person's or an
	// agent's line made by token add carries it unless --expires never was typed; a node's
	// never does, and a line from before the field has none (plans/two-tenants.md, decision 9).
	Expires string `json:"expires,omitempty"`
	// EnrolBy is, on a node's line, when a first enrolment must happen by, in AddedLayout;
	// none, no limit. token add --node --expires D writes it (Principal.EnrolBy).
	EnrolBy string `json:"enrol_by,omitempty"`
}

// Line is one token line as enrolment reads it.
type Line struct {
	ID, For    ident.ID
	Type, Name string
	Person     string
	Roles      []string
	Tenant     string   // where the roles hold, as a path; "" is the root tenant
	Added      string   // when the line was added; "" for a line from before that was kept
	Expires    string   // when the line expires; "" never
	EnrolBy    string   // a node's line: when a first enrolment must happen by; "" no limit
	Hash       [32]byte // the token's SHA-256, which is all the file holds of it
}

// Expired says whether the line has expired by now: its expires is set and not after now. A
// line whose expires does not parse counts as expired; LoadTokens refuses such a file.
func (l Line) Expired(now time.Time) bool {
	if l.Expires == "" {
		return false
	}
	at, err := time.Parse(time.RFC3339Nano, l.Expires)
	return err != nil || !now.Before(at)
}

func (l tokenLine) principal() (Principal, error) {
	p := Principal{ID: l.ID, Roles: l.Roles, Tenant: l.Tenant}
	if l.Expires != "" {
		at, err := time.Parse(time.RFC3339Nano, l.Expires)
		if err != nil {
			return Principal{}, fmt.Errorf("expires %q is not a time (RFC 3339)", l.Expires)
		}
		p.Expires = at
	}
	if l.EnrolBy != "" {
		at, err := time.Parse(time.RFC3339Nano, l.EnrolBy)
		if err != nil {
			return Principal{}, fmt.Errorf("enrol_by %q is not a time (RFC 3339)", l.EnrolBy)
		}
		p.EnrolBy = at
	}
	switch l.Type {
	case "person":
		p.Person = l.Name
	case "agent":
		p.Person, p.Agent, p.PersonID = l.Person, l.Name, l.For
	case "node":
		p.Node = l.Name
	}
	return p, nil
}

// Tokens maps the SHA-256 of each bearer token to its principal. The file never holds a token.
type Tokens struct {
	path   string
	mu     sync.RWMutex
	byHash map[[32]byte]Principal
	lines  []Line
	seen   os.FileInfo // the file as it was when read
	// lost are the nodes a restore's owner gave as lost, each with the restore's time. A
	// node line under such a name stands only if token add wrote it after that time;
	// refused are the lines that do not, as of the last read.
	lost    map[string]time.Time
	refused map[[32]byte]bool
	why     map[[32]byte]string // for each refused line, the reason in a sentence
	// gone are the node tokens whose lines left the file while this server ran, by hash, with
	// the node each named. Such a token gives no standing; it only lets the server know which
	// node's agent is calling, to tell a removed node's agent that it was removed (GoneNode).
	gone map[[32]byte]string
	// next is the first expiry still to come when the file was read; zero, none. Once it has
	// passed, the tokens in force are no longer what the file was read as (Changed).
	next time.Time
}

// GoneNode says which node a token named whose line was removed from the file while this
// server ran. It is kept in memory only: after a restart no removed token is known.
func (t *Tokens) GoneNode(h [32]byte) (string, bool) {
	t.mu.RLock()
	defer t.mu.RUnlock()
	n, ok := t.gone[h]
	return n, ok
}

// Path is the token file's path.
func (t *Tokens) Path() string { return t.path }

// RefuseNodes makes every token line of these nodes that was added before at unknown, in
// whatever token file is read, now and after every reload. The server calls it at start with
// the nodes a restore's marker gives as lost: a lost node's old agent stays out even when the
// server reads a token file the restore did not write. Which lines count as from before is
// notAfter's rule: it fails closed.
func (t *Tokens) RefuseNodes(names []string, at time.Time) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.lost == nil {
		t.lost = map[string]time.Time{}
	}
	for _, n := range names {
		t.lost[n] = at.UTC()
	}
	t.markRefused()
}

// AddedLayout is how token add writes a line's time: always nine digits of a second, so a
// line that carries a finer time is told from an older build's by the point in it.
const AddedLayout = "2006-01-02T15:04:05.000000000Z07:00"

// notAfter says whether a line with this added time must be taken as from before the restore
// at at, and why. A node given as lost is locked out, so a line that cannot be told from an
// older one is refused, never let stand:
//
//   - no time, or one that does not parse: from before lines carried a time;
//   - a time with a fraction of a second: compared exactly, and one equal to the restore's
//     is refused;
//   - a whole-second time, as older builds wrote: refused when its second is the restore's
//     second or an earlier one, since the line may be from before the restore within it. A
//     fraction written after a comma, which the parser also takes, is cut to its second and
//     falls here.
func notAfter(added string, at time.Time) (bool, string) {
	a, err := time.Parse(time.RFC3339, added)
	switch {
	case err != nil:
		return true, "it carries no time, so it is taken as added before the restore of " + at.Format(time.RFC3339Nano)
	case strings.Contains(added, "."):
		return !a.After(at), "it was added before the restore of " + at.Format(time.RFC3339Nano)
	case a.Truncate(time.Second).Before(at.Truncate(time.Second)):
		return true, "it was added before the restore of " + at.Format(time.RFC3339Nano)
	case a.Truncate(time.Second).Equal(at.Truncate(time.Second)):
		return true, "its time is kept to the second and is the second of the restore of " + at.Format(time.RFC3339Nano) + ", so it cannot be told from a line added before the restore"
	}
	return false, ""
}

// Added is the time the token line with this SHA-256 was added, as token add wrote it
// (AddedLayout); "" when the line carries none, or there is no such line.
func (t *Tokens) Added(h [32]byte) string {
	t.mu.RLock()
	defer t.mu.RUnlock()
	for _, l := range t.lines {
		if l.Hash == h {
			return l.Added
		}
	}
	return ""
}

// AddedAfter says whether a token line with this added time was added after at, by notAfter's
// rule, the restore lock-out's: it fails closed. A line with no time, or a whole-second time
// in at's second or before it, was not.
func AddedAfter(added string, at time.Time) bool {
	before, _ := notAfter(added, at)
	return !before
}

// markRefused works out the refused lines again; the caller holds the lock.
func (t *Tokens) markRefused() {
	t.refused, t.why = map[[32]byte]bool{}, map[[32]byte]string{}
	// The lines from before the restore; then the lines added since that carry the same actor.
	// token add gives a node's new line the identity of a line already there for the node, and
	// the restore retired that actor, so such a line cannot enrol: it is refused here, with the
	// reason, instead of failing enrolment for the whole file.
	dead := map[ident.ID]bool{}
	for _, l := range t.lines {
		at, ok := t.lost[l.Name]
		if !ok || l.Type != "node" {
			continue
		}
		if before, why := notAfter(l.Added, at); before {
			t.refused[l.Hash], dead[l.ID] = true, true
			t.why[l.Hash] = fmt.Sprintf("%s, where node %s was given as lost. Remove it: nextgen token remove --file %s --node %s", why, l.Name, t.path, l.Name)
		}
	}
	for _, l := range t.lines {
		if _, ok := t.lost[l.Name]; ok && l.Type == "node" && !t.refused[l.Hash] && dead[l.ID] {
			t.refused[l.Hash] = true
			t.why[l.Hash] = fmt.Sprintf("it was added beside node %s's line from before the restore, so it carries that line's actor, which ended when the node was given as lost. Run nextgen token remove --file %s --node %s, then nextgen token add --file %s --node %s, and give the agent the new token", l.Name, t.path, l.Name, t.path, l.Name)
		}
	}
}

// WhyRefused is why RefuseNodes keeps the line with this SHA-256 out, or "" if it does not.
func (t *Tokens) WhyRefused(h [32]byte) string {
	t.mu.RLock()
	defer t.mu.RUnlock()
	return t.why[h]
}

// LostNodeLines counts the lines the token file at path holds for the node that are taken as
// added before at (notAfter): the lines a server restored with the node given as lost
// refuses, and beside which a new line would carry a retired actor.
func LostNodeLines(path, node string, at time.Time) (int, error) {
	lines, err := readLines(path)
	if err != nil {
		return 0, err
	}
	n := 0
	at = at.UTC()
	for _, x := range lines {
		if x.Type != "node" || x.Name != node {
			continue
		}
		if before, _ := notAfter(x.Added, at); before {
			n++
		}
	}
	return n, nil
}

// Refused are the node lines the file holds that RefuseNodes keeps out.
func (t *Tokens) Refused() []Line {
	t.mu.RLock()
	defer t.mu.RUnlock()
	var out []Line
	for _, l := range t.lines {
		if t.refused[l.Hash] {
			out = append(out, l)
		}
	}
	return out
}

// Check says whether the token file can be read now: it is there, a regular file, and opens.
// Changed cannot tell: a file that is gone or closed to this user "has not changed".
func (t *Tokens) Check() error {
	fi, err := os.Stat(t.path)
	if err != nil {
		return err
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("%s is not a regular file", t.path)
	}
	f, err := os.Open(t.path)
	if err != nil {
		return err
	}
	return f.Close()
}

// Changed says whether the token file is no longer the file that was read: another file under
// the name, another size or another modification time. `token add` appends and `token remove`
// rewrites, so each changes one of them. A line that expired since the file was read counts
// as a change too, so that the server enrols again (its grants go) and ends what was open
// with it. A file that cannot be read has not changed: the tokens in force stay.
func (t *Tokens) Changed() bool {
	fi, err := os.Stat(t.path)
	if err != nil {
		return false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	if !t.next.IsZero() && !time.Now().Before(t.next) {
		return true
	}
	return t.seen == nil || !os.SameFile(fi, t.seen) || fi.Size() != t.seen.Size() || !fi.ModTime().Equal(t.seen.ModTime())
}

// Lines are the file's lines, in order, for enrolment, without the lines RefuseNodes keeps
// out: such a node is, to enrolment, a node with no token. A line that has expired is there
// with no roles: its actor stays, so a new token for the same person is the same actor and
// writer, and its grants go (plans/two-tenants.md, decisions 5 and 9).
func (t *Tokens) Lines() []Line {
	t.mu.RLock()
	defer t.mu.RUnlock()
	now := time.Now()
	var out []Line
	for _, l := range t.lines {
		if t.refused[l.Hash] {
			continue
		}
		if l.Expired(now) {
			l.Roles = nil
		}
		out = append(out, l)
	}
	return out
}

// Reload reads the token file again, for enrolment after start. On an error the tokens in
// force stay.
func (t *Tokens) Reload() error {
	n, err := LoadTokens(t.path)
	if err != nil {
		return err
	}
	t.mu.Lock()
	for h, p := range t.byHash {
		if _, still := n.byHash[h]; !still && p.Node != "" {
			if t.gone == nil {
				t.gone = map[[32]byte]string{}
			}
			t.gone[h] = p.Node
		}
	}
	t.byHash, t.lines, t.seen, t.next = n.byHash, n.lines, n.seen, n.next
	t.markRefused()
	t.mu.Unlock()
	return nil
}

// ErrOldFormat means the token file is from a release before entry format 2: a line has no
// actor identity.
var ErrOldFormat = errors.New("token file format")

// LoadTokens reads a token file: JSON lines of {"sha256","id","type","name","person","for",
// "roles"}. The file must not be readable or writable by group or others. A line with no actor
// identity is from an earlier release: it is refused with ErrOldFormat, naming the line.
func LoadTokens(path string) (*Tokens, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if fi.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("token file %s has mode %v; it must be 0600", path, fi.Mode().Perm())
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	t := &Tokens{path: path, byHash: map[[32]byte]Principal{}, seen: fi}
	now := time.Now()
	sc := bufio.NewScanner(bytes.NewReader(b))
	for n := 1; sc.Scan(); n++ {
		if len(bytes.TrimSpace(sc.Bytes())) == 0 {
			continue
		}
		var l tokenLine
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			return nil, fmt.Errorf("%s line %d: %v", path, n, err)
		}
		if l.ID.IsZero() {
			return nil, fmt.Errorf("%s line %d has no actor identity: a token file from before format 2; make the tokens again with token add: %w", path, n, ErrOldFormat)
		}
		var h [32]byte
		if x, err := hex.DecodeString(l.SHA256); err != nil || len(x) != 32 {
			return nil, fmt.Errorf("%s line %d: sha256 is not 64 hex digits", path, n)
		} else {
			copy(h[:], x)
		}
		p, err := l.principal()
		if err == nil {
			err = p.check()
		}
		if err != nil {
			return nil, fmt.Errorf("%s line %d: %v", path, n, err)
		}
		if p.Expires.After(now) && (t.next.IsZero() || p.Expires.Before(t.next)) {
			t.next = p.Expires
		}
		if l.Type == "agent" && l.For.IsZero() {
			return nil, fmt.Errorf("%s line %d: an agent's line needs its person's identity", path, n)
		}
		t.byHash[h] = p
		t.lines = append(t.lines, Line{ID: l.ID, For: l.For, Type: l.Type, Name: l.Name, Person: l.Person, Roles: l.Roles, Tenant: l.Tenant, Added: l.Added, Expires: l.Expires, EnrolBy: l.EnrolBy, Hash: h})
	}
	return t, sc.Err()
}

// Principal returns the principal a bearer token stands for, while its line stands: not one
// RefuseNodes keeps out, and not one that has expired.
func (t *Tokens) Principal(bearer string) (Principal, bool) {
	p, ok := t.lookup(sha256.Sum256([]byte(bearer)))
	if !ok || p.ExpiredBy(time.Now()) {
		return Principal{}, false
	}
	return p, true
}

// lookup is the principal of the line with this SHA-256, expired or not, unless RefuseNodes
// keeps it out.
func (t *Tokens) lookup(h [32]byte) (Principal, bool) {
	t.mu.RLock()
	defer t.mu.RUnlock()
	if t.refused[h] {
		return Principal{}, false
	}
	for k, p := range t.byHash {
		if subtle.ConstantTimeCompare(k[:], h[:]) == 1 {
			return p, true
		}
	}
	return Principal{}, false
}

// Find is the token's principal with its SHA-256: what names the token's line while a
// long-lived connection made with it stays open. Unlike Principal, it finds a line that has
// expired, with its Expires, so that the authorization hook, which refuses it first of all,
// can say when it expired (Authorize). The API runs Authorize on every principal it finds.
func (t *Tokens) Find(bearer string) (Principal, [32]byte, bool) {
	h := sha256.Sum256([]byte(bearer))
	p, ok := t.lookup(h)
	return p, h, ok
}

// Has says whether the file, as last read, holds a line for the token with this SHA-256 that
// still stands: an expired line does not, so what was opened with it ends (the API's
// endWithout, run once a second when a line has expired: Changed).
func (t *Tokens) Has(h [32]byte) bool {
	t.mu.RLock()
	defer t.mu.RUnlock()
	p, ok := t.byHash[h]
	return ok && !t.refused[h] && !p.ExpiredBy(time.Now())
}

// AddToken makes a new token for p, appends its line to the file (created 0600), and returns
// the token and the actor's identity. The token is shown once and never stored.
//
// It chooses the actor's identity, the only identity chosen outside admission: the identity
// of a line already in the file for the same actor (type and name, and an agent's person),
// or a new one. So a second token for one person is the same actor, and a person removed and
// added again is a new actor. An agent's person takes the identity of the person's line, or a
// new one if the file has none.
func AddToken(path string, p Principal) (string, ident.ID, error) {
	if err := p.check(); err != nil {
		return "", ident.ID{}, err
	}
	lines, err := readLines(path)
	if err != nil {
		return "", ident.ID{}, err
	}
	l := tokenLine{Roles: p.Roles, Tenant: p.Tenant}
	if !p.Expires.IsZero() {
		l.Expires = p.Expires.UTC().Format(AddedLayout)
	}
	if !p.EnrolBy.IsZero() {
		l.EnrolBy = p.EnrolBy.UTC().Format(AddedLayout)
	}
	if l.Tenant == "root" {
		l.Tenant = ""
	}
	switch {
	case p.Node != "":
		l.Type, l.Name = "node", p.Node
	case p.Agent != "":
		l.Type, l.Name, l.Person = "agent", p.Agent, p.Person
	default:
		l.Type, l.Name = "person", p.Person
	}
	for _, x := range lines {
		switch {
		case x.Type == l.Type && x.Name == l.Name && x.Person == l.Person:
			l.ID = x.ID
		case l.Type == "agent" && x.Type == "person" && x.Name == p.Person:
			l.For = x.ID
		case l.Type == "agent" && x.Type == "agent" && x.Person == p.Person && l.For.IsZero():
			l.For = x.For
		}
	}
	if l.ID.IsZero() {
		l.ID = ident.New()
	}
	if l.Type == "agent" && l.For.IsZero() {
		l.For = ident.New()
	}
	var raw [32]byte
	rand.Read(raw[:])
	token := base64.RawURLEncoding.EncodeToString(raw[:])
	h := sha256.Sum256([]byte(token))
	l.SHA256 = hex.EncodeToString(h[:])
	l.Added = time.Now().UTC().Format(AddedLayout)
	line, err := json.Marshal(l)
	if err != nil {
		return "", ident.ID{}, err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return "", ident.ID{}, err
	}
	if fi, err := f.Stat(); err == nil && fi.Mode().Perm()&0o077 != 0 {
		f.Close()
		return "", ident.ID{}, fmt.Errorf("token file %s has mode %v; it must be 0600", path, fi.Mode().Perm())
	}
	if _, err := f.Write(append(line, '\n')); err != nil {
		f.Close()
		return "", ident.ID{}, err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return "", ident.ID{}, err
	}
	return token, l.ID, f.Close()
}

// FileLines reads a token file's lines, in order, for token list: every line, expired or
// not, with its roles. A missing file has none. It does not check the file's mode.
func FileLines(path string) ([]Line, error) {
	raw, err := readLines(path)
	if err != nil {
		return nil, err
	}
	out := make([]Line, 0, len(raw))
	for _, l := range raw {
		out = append(out, l.line())
	}
	return out, nil
}

func (l tokenLine) line() Line {
	var h [32]byte
	if x, err := hex.DecodeString(l.SHA256); err == nil && len(x) == 32 {
		copy(h[:], x)
	}
	return Line{ID: l.ID, For: l.For, Type: l.Type, Name: l.Name, Person: l.Person, Roles: l.Roles, Tenant: l.Tenant, Added: l.Added, Expires: l.Expires, EnrolBy: l.EnrolBy, Hash: h}
}

// HashPrefixLen is the fewest hex digits of a token's SHA-256 that token remove --hash takes:
// as many as token list shows.
const HashPrefixLen = 8

// RemoveHash removes the one line whose token's SHA-256 starts with prefix (hex, at least
// HashPrefixLen digits), through a temporary file and a rename, and returns it. A prefix that
// matches no line, or more than one, removes nothing. The actor's other lines stay, so its
// other tokens still work; with none left, enrolment retires it, as after token remove
// --person.
func RemoveHash(path, prefix string) (Line, error) {
	prefix = strings.ToLower(prefix)
	if len(prefix) < HashPrefixLen || len(prefix) > 64 || strings.Trim(prefix, "0123456789abcdef") != "" {
		return Line{}, fmt.Errorf("--hash %q: give at least %d hex digits of the token's SHA-256, as token list shows them", prefix, HashPrefixLen)
	}
	raw, err := readLines(path)
	if err != nil {
		return Line{}, err
	}
	at := -1
	for i, l := range raw {
		if !strings.HasPrefix(l.SHA256, prefix) {
			continue
		}
		if at >= 0 {
			return Line{}, fmt.Errorf("%s holds more than one line whose SHA-256 starts %s: give more digits", path, prefix)
		}
		at = i
	}
	if at < 0 {
		return Line{}, fmt.Errorf("%s holds no line whose SHA-256 starts %s", path, prefix)
	}
	gone := raw[at]
	if err := writeLines(path, slices.Delete(raw, at, at+1)); err != nil {
		return Line{}, err
	}
	return gone.line(), nil
}

// writeLines rewrites a token file with these lines, mode 0600, through a temporary file and
// a rename.
func writeLines(path string, lines []tokenLine) error {
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	for _, l := range lines {
		b, err := json.Marshal(l)
		if err == nil {
			_, err = f.Write(append(b, '\n'))
		}
		if err != nil {
			f.Close()
			return err
		}
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// readLines reads a token file's lines; a missing file has none.
func readLines(path string) ([]tokenLine, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []tokenLine
	for n, raw := range bytes.Split(b, []byte("\n")) {
		if len(bytes.TrimSpace(raw)) == 0 {
			continue
		}
		var l tokenLine
		if err := json.Unmarshal(raw, &l); err != nil {
			return nil, fmt.Errorf("%s line %d: %v", path, n+1, err)
		}
		if l.ID.IsZero() {
			return nil, fmt.Errorf("%s line %d has no actor identity, so it is from an earlier release: %w", path, n+1, ErrOldFormat)
		}
		out = append(out, l)
	}
	return out, nil
}

// RemoveTokens removes every line for one actor: a person (and their agents' lines with it
// when agent is ""), an agent of a person, or a node. It rewrites the file through a
// temporary file and a rename, and returns how many lines it removed. Enrolment retires the
// actors whose lines are gone at the next start.
func RemoveTokens(path string, p Principal) (int, error) {
	lines, err := readLines(path)
	if err != nil {
		return 0, err
	}
	var keep [][]byte
	n := 0
	for _, l := range lines {
		gone := false
		switch {
		case p.Node != "":
			gone = l.Type == "node" && l.Name == p.Node
		case p.Agent != "":
			gone = l.Type == "agent" && l.Name == p.Agent && l.Person == p.Person
		default:
			gone = l.Type == "person" && l.Name == p.Person || l.Type == "agent" && l.Person == p.Person
		}
		if gone {
			n++
			continue
		}
		b, err := json.Marshal(l)
		if err != nil {
			return 0, err
		}
		keep = append(keep, b)
	}
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return 0, err
	}
	for _, b := range keep {
		if _, err := f.Write(append(b, '\n')); err != nil {
			f.Close()
			return 0, err
		}
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return 0, err
	}
	if err := f.Close(); err != nil {
		return 0, err
	}
	return n, os.Rename(tmp, path)
}

// check is what a token's principal must be: a person (with an agent or not) and any roles but
// node, or a node with the role node alone.
func (p Principal) check() error {
	if p.Controller != "" {
		return errors.New("a token cannot stand for a controller")
	}
	switch {
	case p.Node != "" && (p.Person != "" || p.Agent != ""):
		return errors.New("a token stands for a person or a node, not both")
	case p.Node != "" && !slices.Equal(p.Roles, []string{"node"}):
		return fmt.Errorf("a node's token has the role node alone, not %v", p.Roles)
	case p.Node == "" && p.Person == "":
		return errors.New("a token needs a person or a node")
	case p.Node == "" && slices.Contains(p.Roles, "node"):
		return errors.New("the role node is for node tokens (--node)")
	case p.Tenant != "" && p.Tenant != "root" && !strings.HasPrefix(p.Tenant, "root/"):
		return fmt.Errorf("tenant %q: a path starts at root", p.Tenant)
	case p.Tenant != "" && p.Tenant != "root" && p.Node != "":
		return errors.New("a node's token holds on the root tenant only")
	case p.Node != "" && !p.Expires.IsZero():
		return errors.New("a node's token does not expire")
	case p.Node == "" && !p.EnrolBy.IsZero():
		return errors.New("an enrol-by time is for a node's token")
	}
	return p.ValidName()
}
