// Package authz holds principals, bearer tokens, the authorization hook and its one role,
// admin (ADR 0022).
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

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

type Principal struct {
	Person     string // the writer of what the person or their agent writes
	Agent      string // an agent acting for Person; recorded as the actor
	Controller string // stage 2: a controller acting for itself, "controller:instances"
	Node       string // stage 2: a node agent; its token names the node, not the agent
	Roles      []string
}

// Writer is assumed choice 3, in one place: when an agent acts for a person, the person is the
// writer. To overturn it, return the agent here. Groups as writers are not built.
func (p Principal) Writer() string {
	if p.Controller != "" {
		return p.Controller
	}
	return p.Person
}

// Actor names who sent the request: "owner", "owner via agent-a", "controller:instances" or
// "node:fake-a". Request IDs are scoped to it. The string is unambiguous because ValidName
// refuses spaces and colons in every name a token holds, so only the release's controllers and
// node principals carry a colon, each with its own prefix.
func (p Principal) Actor() string {
	switch {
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

// Authorizer is the authorization hook. Policy comes later; AdminOnly is all there is now.
type Authorizer interface {
	Authorize(ctx context.Context, r Request) error
}

// ErrDenied is the hook's refusal, code A0101.
var ErrDenied = errors.New("A0101")

// AdminOnly lets the role admin do everything and refuses everyone else.
type AdminOnly struct{}

func (AdminOnly) Authorize(_ context.Context, r Request) error {
	if r.Op == Node {
		if r.Principal.Node != "" && slices.Contains(r.Principal.Roles, "node") {
			return nil
		}
		return fmt.Errorf("error[%w] %s may not open a node's session: only a node token may", ErrDenied, r.Principal.Actor())
	}
	if r.Principal.Node == "" && slices.Contains(r.Principal.Roles, "admin") {
		return nil
	}
	where := ""
	if r.Tenant != "" {
		where = " in tenant " + r.Tenant
	}
	return fmt.Errorf("error[%w] %s may not %s%s: only the admin role is built", ErrDenied, r.Principal.Actor(), r.Op, where)
}

// Meter is the metering hook: a counter in stage 1, budgets later.
type Meter interface {
	Write(tenant ident.ID, rows, bytes int)
}

type tokenLine struct {
	SHA256 string   `json:"sha256"`
	Person string   `json:"person"`
	Agent  string   `json:"agent,omitempty"`
	Node   string   `json:"node,omitempty"`
	Roles  []string `json:"roles"`
}

// Tokens maps the SHA-256 of each bearer token to its principal. The file never holds a token.
type Tokens struct{ byHash map[[32]byte]Principal }

// LoadTokens reads a token file: JSON lines of {"sha256","person","agent","node","roles"}. A
// line has a person or a node, not both; a node's role is node. The file
// must not be readable or writable by group or others.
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
	t := &Tokens{byHash: map[[32]byte]Principal{}}
	sc := bufio.NewScanner(bytes.NewReader(b))
	for n := 1; sc.Scan(); n++ {
		if len(bytes.TrimSpace(sc.Bytes())) == 0 {
			continue
		}
		var l tokenLine
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			return nil, fmt.Errorf("%s line %d: %v", path, n, err)
		}
		var h [32]byte
		if x, err := hex.DecodeString(l.SHA256); err != nil || len(x) != 32 {
			return nil, fmt.Errorf("%s line %d: sha256 is not 64 hex digits", path, n)
		} else {
			copy(h[:], x)
		}
		p := Principal{Person: l.Person, Agent: l.Agent, Node: l.Node, Roles: l.Roles}
		if err := p.check(); err != nil {
			return nil, fmt.Errorf("%s line %d: %v", path, n, err)
		}
		t.byHash[h] = p
	}
	return t, sc.Err()
}

// Principal returns the principal a bearer token stands for.
func (t *Tokens) Principal(bearer string) (Principal, bool) {
	h := sha256.Sum256([]byte(bearer))
	for k, p := range t.byHash {
		if subtle.ConstantTimeCompare(k[:], h[:]) == 1 {
			return p, true
		}
	}
	return Principal{}, false
}

// AddToken makes a new token for p, appends its hash to the file (created 0600), and returns
// the token. It is shown once and never stored.
func AddToken(path string, p Principal) (string, error) {
	if err := p.check(); err != nil {
		return "", err
	}
	var raw [32]byte
	rand.Read(raw[:])
	token := base64.RawURLEncoding.EncodeToString(raw[:])
	h := sha256.Sum256([]byte(token))
	line, err := json.Marshal(tokenLine{SHA256: hex.EncodeToString(h[:]), Person: p.Person, Agent: p.Agent, Node: p.Node, Roles: p.Roles})
	if err != nil {
		return "", err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err != nil {
		return "", err
	}
	if fi, err := f.Stat(); err == nil && fi.Mode().Perm()&0o077 != 0 {
		f.Close()
		return "", fmt.Errorf("token file %s has mode %v; it must be 0600", path, fi.Mode().Perm())
	}
	if _, err := f.Write(append(line, '\n')); err != nil {
		f.Close()
		return "", err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return "", err
	}
	return token, f.Close()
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
	}
	return p.ValidName()
}
