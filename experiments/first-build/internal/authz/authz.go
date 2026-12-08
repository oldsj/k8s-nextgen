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

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

type Principal struct {
	Person     string // the writer of what the person or their agent writes
	Agent      string // an agent acting for Person; recorded as the actor
	Controller string // stage 2: a controller acting for itself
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

// Actor names who sent the request: "owner" or "owner via agent-a". Request IDs are scoped to it.
// The string is unambiguous because ValidName refuses spaces in every name it joins.
func (p Principal) Actor() string {
	switch {
	case p.Controller != "":
		return p.Controller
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
	for _, n := range []struct{ what, v string }{{"person", p.Person}, {"agent", p.Agent}, {"controller", p.Controller}} {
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
	if slices.Contains(r.Principal.Roles, "admin") {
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
	Roles  []string `json:"roles"`
}

// Tokens maps the SHA-256 of each bearer token to its principal. The file never holds a token.
type Tokens struct{ byHash map[[32]byte]Principal }

// LoadTokens reads a token file: JSON lines of {"sha256","person","agent","roles"}. The file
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
		if l.Person == "" {
			return nil, fmt.Errorf("%s line %d: no person", path, n)
		}
		if err := (Principal{Person: l.Person, Agent: l.Agent}).ValidName(); err != nil {
			return nil, fmt.Errorf("%s line %d: %v", path, n, err)
		}
		t.byHash[h] = Principal{Person: l.Person, Agent: l.Agent, Roles: l.Roles}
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
	if p.Person == "" {
		return "", errors.New("a token needs a person")
	}
	if err := p.ValidName(); err != nil {
		return "", err
	}
	var raw [32]byte
	rand.Read(raw[:])
	token := base64.RawURLEncoding.EncodeToString(raw[:])
	h := sha256.Sum256([]byte(token))
	line, err := json.Marshal(tokenLine{SHA256: hex.EncodeToString(h[:]), Person: p.Person, Agent: p.Agent, Roles: p.Roles})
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
