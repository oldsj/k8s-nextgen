package cli

// Where a client command finds its token and its server (plans/two-tenants.md, decisions 7
// and 8, slice C1; plans/first-fifteen-minutes.md, decision 10, slice 3). One order, the first
// source that is there wins, and a source that is there but wrong is an error, never a reason
// to try the next one:
//
//  1. --token on the command line: refused, before anything is read or sent.
//  2. $NEXTGEN_CREDENTIAL: a credential file (JSON: the server, its authority's pin, the token,
//     and for the reader the actor, tenant and roles), as `token add --out` writes it.
//  3. $NEXTGEN_TOKEN: a token alone. It goes where --server or --dir say, else to the
//     install's server on this machine.
//  4. The person's own credential file: $XDG_CONFIG_HOME/nextgen/credential, else
//     ~/.config/nextgen/credential.
//  5. The install's owner token on this machine, /etc/nextgen/owner.token (root's), with the
//     server from /var/lib/nextgen/server/nextgen.addr and the tenant from the token's line in
//     /etc/nextgen/tokens. A token whose roles hold on the root acts, when no --tenant is given,
//     in the tenant the bundle's install declared in its first run (tenant=NAME in
//     /etc/nextgen/bundle.record; plans/first-fifteen-minutes.md, decision 10 and slice 4's
//     fallback), else in the root. So `sudo nextgen list workload` names no server, token or
//     tenant.
//
// A token from a file (2, 4, 5) is sent only to that file's server: --server or --dir naming
// another is refused, naming both (decision 8). A file readable by group or others is refused
// with the chmod that fixes it.

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority/trust"
	"github.com/oldsj/k8s-nextgen/internal/authz"
)

// Credential is a credential file: a bearer token and the one server it is for. Actor, Tenant,
// Roles, Made and Expires are for the person reading it; the server is the judge of what the
// token may do. Expires is also read before anything is sent: an expired credential is refused
// here, with the next command, rather than by the server.
type Credential struct {
	Server    string   `json:"server"`              // http://127.0.0.1:PORT, or https://HOST:PORT with Authority
	Authority string   `json:"authority,omitempty"` // the cluster authority's pin(s), sha256:HEX[,sha256:HEX]
	Token     string   `json:"token"`
	Actor     string   `json:"actor,omitempty"`
	Tenant    string   `json:"tenant,omitempty"` // where the token's roles hold, as a path
	Roles     []string `json:"roles,omitempty"`
	Made      string   `json:"made,omitempty"`    // RFC 3339
	Expires   string   `json:"expires,omitempty"` // RFC 3339, when the token's line expires; none, never
	// A node's credential file (plans/second-node.md, decision 2) also names the node, the
	// architecture of the binary that made it (on the control plane's machine, the cluster's),
	// and when a first enrolment must happen by. The agent takes the server, the pin and the
	// node from it (cmd/nextgen/token_flag.go); install --join reads the architecture and the
	// time before it changes anything.
	Node    string `json:"node,omitempty"`
	Arch    string `json:"arch,omitempty"`
	EnrolBy string `json:"enrol_by,omitempty"` // RFC 3339; none, no limit
}

// The install's paths (scripts/home-trial/install.sh). Under NEXTGEN_TEST_HOOKS=1,
// NEXTGEN_TEST_ROOT puts them under another folder, so a script can show slice 3 on a laptop.
const (
	installOwnerToken = "/etc/nextgen/owner.token"
	installTokens     = "/etc/nextgen/tokens"
	installAddr       = "/var/lib/nextgen/server/nextgen.addr"
	installRecord     = "/etc/nextgen/bundle.record" // the bundle's install (scripts/first/install)
)

// firstRunTenant is where the install's owner token acts when no --tenant is given: the tenant
// the bundle's install declared in its first run, as root/NAME, else the root. A record that
// cannot be read, or names no tenant, or a name that is not a name, leaves the root.
func firstRunTenant() string {
	b, err := readPrivate(installPath(installRecord), "install record")
	if err != nil {
		return "root"
	}
	name := ""
	for _, l := range strings.Split(string(b), "\n") {
		if v, ok := strings.CutPrefix(strings.TrimSpace(l), "tenant="); ok {
			name = v
		}
	}
	if name == "" || tenantPathOK(TenantPath(name)) != nil {
		return "root"
	}
	return TenantPath(name)
}

func installPath(p string) string {
	if r := os.Getenv("NEXTGEN_TEST_ROOT"); r != "" && os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		return filepath.Join(r, p)
	}
	return p
}

// personCredentialPath is source 4's file, or "" when there is no home to put it in.
func personCredentialPath() string {
	if x := os.Getenv("XDG_CONFIG_HOME"); x != "" && filepath.IsAbs(x) {
		return filepath.Join(x, "nextgen", "credential")
	}
	if h, err := os.UserHomeDir(); err == nil && h != "" {
		return filepath.Join(h, ".config", "nextgen", "credential")
	}
	return ""
}

// resolved is what the lookup found: where to send, with what, and the tenant a write goes to
// when none is given ("" when not known).
type resolved struct {
	dir, server string
	token       string
	pins        []string
	tenant      string
	err         error
	done        bool
}

// refusedToken is what --token on a client command prints. The value given is never printed.
const refusedToken = "--token is refused: a token on the command line is seen by every user of this machine in the process list, and is kept in shell history. Give it instead in a credential file, named by NEXTGEN_CREDENTIAL (as `nextgen token add --out FILE` writes it), in NEXTGEN_TOKEN, or in %s; on the cluster's own machine, `sudo nextgen ...` reads the install's token by itself"

// resolve runs the lookup once for the command; later calls return the same answer.
func (c conn) resolve() (*resolved, error) {
	if c.res.done {
		return c.res, c.res.err
	}
	c.res.done = true
	c.res.err = c.lookup(c.res)
	return c.res, c.res.err
}

func (c conn) lookup(r *resolved) error {
	if *c.tokenGiven {
		return fmt.Errorf(refusedToken, personCredentialPath())
	}
	pin := *c.authority
	if pin == "" {
		pin = os.Getenv("NEXTGEN_AUTHORITY")
	}
	if p := os.Getenv("NEXTGEN_CREDENTIAL"); p != "" {
		cr, err := ReadCredential(p)
		if err != nil {
			return err
		}
		return c.fromFile(r, p, cr.Server, cr.Authority, cr.Token, cr.Tenant, pin)
	}
	if tok := os.Getenv("NEXTGEN_TOKEN"); tok != "" {
		// Read once, then out of this process's environment, so that nothing the command
		// starts (the authoring evaluator) inherits it.
		os.Unsetenv("NEXTGEN_TOKEN")
		r.token, r.dir, r.server = tok, *c.dir, *c.server
		if r.dir == "" && r.server == "" {
			if b, err := os.ReadFile(installPath(installAddr)); err == nil && len(strings.TrimSpace(string(b))) > 0 {
				r.server = "http://" + strings.TrimSpace(string(b))
			}
		}
		return setPins(r, pin)
	}
	tried := []string{"NEXTGEN_CREDENTIAL: not set", "NEXTGEN_TOKEN: not set"}
	if p := personCredentialPath(); p != "" {
		if _, err := os.Lstat(p); err == nil {
			cr, err := ReadCredential(p)
			if err != nil {
				return err
			}
			return c.fromFile(r, p, cr.Server, cr.Authority, cr.Token, cr.Tenant, pin)
		}
		tried = append(tried, p+": not there")
	}
	own := installPath(installOwnerToken)
	b, err := readPrivate(own, "token file")
	switch {
	case err == nil:
		tok := strings.TrimSpace(string(b))
		if tok == "" {
			return fmt.Errorf("token file %s is empty", own)
		}
		a, aerr := os.ReadFile(installPath(installAddr))
		if aerr != nil || strings.TrimSpace(string(a)) == "" {
			return fmt.Errorf("%s holds the owner's token, but %s names no server: is nextgen-server running? (systemctl status nextgen-server)", own, installPath(installAddr))
		}
		tenant := ""
		if t, terr := authz.LoadTokens(installPath(installTokens)); terr == nil {
			if p, ok := t.Principal(tok); ok {
				tenant = p.Tenant
				if tenant == "" || tenant == "root" {
					tenant = firstRunTenant()
				}
			}
		}
		return c.fromFile(r, own, "http://"+strings.TrimSpace(string(a)), "", tok, tenant, pin)
	case errors.Is(err, fs.ErrPermission):
		tried = append(tried, own+": there, readable by root only")
		return noCredential(tried, true)
	case errors.Is(err, fs.ErrNotExist):
		tried = append(tried, own+": not there (an install puts the owner's token here)")
		return noCredential(tried, false)
	}
	return err
}

// fromFile takes a token that came from the file at path, for the server srv, and holds the
// command to that server (decision 8).
func (c conn) fromFile(r *resolved, path, srv, filePin, tok, tenant, pin string) error {
	srv = strings.TrimRight(srv, "/")
	if pin != "" && filePin != "" && !samePins(pin, filePin) {
		return fmt.Errorf("the credential %s pins the authority %s; this command gives %s (--authority or NEXTGEN_AUTHORITY). A credential is for one server: leave the pin out, or give the other server's own credential with NEXTGEN_CREDENTIAL", path, filePin, pin)
	}
	if filePin != "" {
		pin = filePin
	}
	if named, ok := c.named(); ok && !sameServer(named, srv, *c.dir) {
		return fmt.Errorf("the credential %s is for %s; this command names %s. Its token is sent only to its own server: leave out --server and --dir to use %s, or give the other server's own credential with NEXTGEN_CREDENTIAL", path, srv, named, srv)
	}
	r.server, r.token, r.tenant = srv, tok, tenant
	return setPins(r, pin)
}

// named is the server --server or --dir names, as written.
func (c conn) named() (string, bool) {
	switch {
	case *c.server != "":
		return *c.server, true
	case *c.dir != "":
		return "--dir " + *c.dir, true
	}
	return "", false
}

// sameServer says whether what --server or --dir names is srv. --dir is read: its
// nextgen.addr (plain) or nextgen.tls-addr names the server.
func sameServer(named, srv, dir string) bool {
	if dir != "" && strings.HasPrefix(named, "--dir ") {
		for _, f := range [][2]string{{"nextgen.addr", "http://"}, {"nextgen.tls-addr", "https://"}} {
			if b, err := os.ReadFile(filepath.Join(dir, f[0])); err == nil && normURL(f[1]+strings.TrimSpace(string(b))) == normURL(srv) {
				return true
			}
		}
		return false
	}
	return normURL(named) == normURL(srv)
}

func normURL(s string) string {
	u, err := url.Parse(strings.TrimRight(s, "/"))
	if err != nil {
		return s
	}
	return strings.ToLower(u.Scheme) + "://" + strings.ToLower(u.Host) + u.Path
}

func samePins(a, b string) bool {
	pa, ea := trust.ParsePins(a)
	pb, eb := trust.ParsePins(b)
	if ea != nil || eb != nil || len(pa) != len(pb) {
		return false
	}
	for i := range pa {
		if pa[i] != pb[i] {
			return false
		}
	}
	return true
}

func setPins(r *resolved, pin string) error {
	if strings.TrimSpace(pin) == "" {
		return nil
	}
	var err error
	r.pins, err = trust.ParsePins(pin)
	return err
}

// noCredential is what a person sees when nothing names a cluster: where it looked, and the
// next command.
func noCredential(tried []string, installHere bool) error {
	var b strings.Builder
	if installHere {
		b.WriteString("no credential this user can read. Looked, in order, at:\n")
	} else {
		b.WriteString("no credential, and no cluster installed on this machine. Looked, in order, at:\n")
	}
	for _, t := range tried {
		b.WriteString("  " + t + "\n")
	}
	cmd := "nextgen " + strings.Join(os.Args[1:], " ")
	p := personCredentialPath()
	if p == "" {
		p = "FILE"
	}
	if installHere {
		fmt.Fprintf(&b, "next: run it as root, which reads the install's token by itself:\n  sudo %s\n", cmd)
		fmt.Fprintf(&b, "or make yourself a credential of your own, once:\n  sudo nextgen token add --file %s --person NAME --role admin --out %s", installTokens, p)
	} else {
		b.WriteString("next: install a cluster on this machine (scripts/home-trial/install.sh install --bin PATH, as root),\n")
		fmt.Fprintf(&b, "or get a credential file from a cluster's owner and save it as %s (mode 0600), or name it in NEXTGEN_CREDENTIAL", p)
	}
	return errors.New(b.String())
}

// readPrivate reads a file that holds a token, refusing one readable or writable by group or
// others. what names it in messages.
func readPrivate(path, what string) ([]byte, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("%s %s is not a regular file", what, path)
	}
	if m := fi.Mode().Perm(); m&0o077 != 0 {
		return nil, fmt.Errorf("%s %s has mode %04o: group or others may read it, so it is not used. Fix it with: chmod 600 %s. If someone else could have read it, take its token as seen: remove its line and make a new one", what, path, uint32(m), path)
	}
	return os.ReadFile(path)
}

// ReadCredential reads and checks a credential file. Nothing is sent before it passes.
func ReadCredential(path string) (Credential, error) {
	var cr Credential
	b, err := readPrivate(path, "credential file")
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return cr, fmt.Errorf("credential file %s: not there", path)
		}
		return cr, err
	}
	if err := json.Unmarshal(b, &cr); err != nil {
		return cr, fmt.Errorf("credential file %s is not a credential (JSON, as `nextgen token add --out` writes it; a token alone goes in NEXTGEN_TOKEN): %v", path, err)
	}
	switch {
	case cr.Token == "":
		return cr, fmt.Errorf("credential file %s holds no token", path)
	case cr.Server == "":
		return cr, fmt.Errorf("credential file %s names no server", path)
	}
	if cr.Expires != "" {
		at, err := time.Parse(time.RFC3339Nano, cr.Expires)
		if err != nil {
			return cr, fmt.Errorf("credential file %s: expires %q is not a time (RFC 3339)", path, cr.Expires)
		}
		if !time.Now().Before(at) {
			return cr, fmt.Errorf("credential file %s has expired: its token's line expired at %s, so the server would refuse it, and nothing was sent. Ask whoever runs the cluster for a new credential (`nextgen token add --file TOKENS --person NAME --role ROLE --out FILE`), then remove this file", path, at.UTC().Format(authz.ShowTime))
		}
	}
	return cr, nil
}

// writeCredential writes a new credential file, mode 0600, and never over one that exists.
// Run under sudo, the file and any folder it made for it are given to the person who ran
// sudo, so that `sudo nextgen token add --out ~/.config/nextgen/credential` leaves a file the
// person can read.
func writeCredential(path string, cr Credential) (owner string, err error) {
	uid, gid := -1, -1
	if os.Geteuid() == 0 {
		if u, e1 := strconv.Atoi(os.Getenv("SUDO_UID")); e1 == nil {
			if g, e2 := strconv.Atoi(os.Getenv("SUDO_GID")); e2 == nil && u != 0 {
				uid, gid = u, g
			}
		}
	}
	var made []string
	for d := filepath.Dir(path); ; d = filepath.Dir(d) {
		if _, err := os.Stat(d); err == nil || d == filepath.Dir(d) {
			break
		}
		made = append(made, d)
	}
	for i := len(made) - 1; i >= 0; i-- {
		if err := os.Mkdir(made[i], 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
			return "", err
		}
		if uid >= 0 {
			os.Chown(made[i], uid, gid)
		}
	}
	b, err := json.MarshalIndent(cr, "", "  ")
	if err != nil {
		return "", err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return "", err
	}
	if uid >= 0 {
		if err := f.Chown(uid, gid); err != nil {
			f.Close()
			os.Remove(path)
			return "", err
		}
		owner = fmt.Sprintf(", given to uid %d, who ran sudo", uid)
	}
	if _, err := f.Write(append(b, '\n')); err != nil {
		f.Close()
		os.Remove(path)
		return "", err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return "", err
	}
	return owner, f.Close()
}

// credentialServer is the server `token add --out` writes into the file: --server, else the
// plain address in DIR/nextgen.addr, else the install's.
func credentialServer(server, dir string) (string, error) {
	if server != "" {
		return strings.TrimRight(server, "/"), nil
	}
	for _, p := range []string{filepath.Join(dir, "nextgen.addr"), installPath(installAddr)} {
		if dir == "" && p == "nextgen.addr" {
			continue
		}
		if b, err := os.ReadFile(p); err == nil && strings.TrimSpace(string(b)) != "" {
			return "http://" + strings.TrimSpace(string(b)), nil
		}
	}
	return "", errors.New("--out needs the server the credential is for: give --server URL (with --authority PIN for https://), or --dir DIR of a running server")
}

func madeNow() string { return time.Now().UTC().Format(time.RFC3339) }
