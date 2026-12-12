// Package gateway is the built-in gateway (plans/home-trial.md, slice 7): the agent's side of
// the local socket (feed.go) and the proxy that `nextgen gateway` runs (proxy.go). It is built
// from Go's standard library: net/http, its reverse proxy and crypto/tls.
//
// The socket. The agent listens on Socket, a Unix stream socket owned by root, group the
// gateway's user, mode 0660, and it accepts a peer only if the kernel's peer credentials show
// root or the gateway's user. The gateway dials it. The agent writes one Snapshot per line as
// JSON, the whole state each time, at once on connect and again whenever it changes. A line
// is at most MaxLine bytes. Nothing flows the other way. The gateway keeps serving its last
// snapshot while the agent is away, and redials every second; so an agent restart drops none
// of its connections, and a gateway restart reloads from the agent.
package gateway

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
)

// Socket is where the agent listens.
const Socket = "/run/nextgen/gateway.sock"

// MaxLine bounds one snapshot on the socket.
const MaxLine = 8 << 20

// Snapshot is everything the gateway serves.
type Snapshot struct {
	Gateways []Gateway `json:"gateways"`
	Certs    []Cert    `json:"certs"`
	// SignIns says how each gateway signs people in (plans/c4-sign-in.md): at most one entry
	// per gateway. A gateway with no entry answers 503 on its signed-in routes.
	SignIns []SignIn `json:"sign_ins,omitempty"`
}

// Gateway is one address the gateway listens on, 443 and 80, and its routes.
type Gateway struct {
	Name    string `json:"name"`
	Address string `json:"address"`
	// Routes holds the routes anyone may reach (who public), and only those.
	Routes []Route `json:"routes"`
	// SignedInRoutes holds the routes a person must sign in to reach (who signed-in). They
	// travel under their own name so that a gateway process from before sign-in was built,
	// which does not know the name, serves 404 for them and never the app.
	SignedInRoutes []Route `json:"signed_in_routes,omitempty"`
	// GroupRoutes holds the signed-in routes narrowed to groups (plans/home-cluster.md, 1.3):
	// a person must sign in, and the provider must list them in one of the route's Groups. They
	// travel under their own name for the same reason: a gateway process from before groups
	// were built serves 404 for them, and never admits every signed-in person.
	GroupRoutes []Route `json:"group_routes,omitempty"`
}

// Route is one host and the instances it reaches.
type Route struct {
	Name     string    `json:"name"`
	Host     string    `json:"host"`
	Backends []Backend `json:"backends"`
	// Who is "public" (or empty, as before sign-in was built) under Routes and "signed-in"
	// under SignedInRoutes. A route whose Who does not fit its list is not served.
	Who string `json:"who,omitempty"`
	// ID is the route object's identity, in its text form. A sign-in is bound to it, so a
	// signed-in route with no ID answers 503.
	ID string `json:"id,omitempty"`
	// Groups is a route's under GroupRoutes: at least one. A person is admitted when the groups
	// their sign-in holds include one of them, compared byte for byte.
	Groups []string `json:"groups,omitempty"`
}

// Backend is one instance: "[v6]:port", and whether it is ready now.
type Backend struct {
	Addr  string `json:"addr"`
	Ready bool   `json:"ready"`
}

// Cert is a certificate chain and its key, both PEM. Names are the names it serves, such as
// "*.home.example.com". The key exists only in memory in the gateway: never on disk there,
// never in a log line.
type Cert struct {
	Names   []string `json:"names"`
	CertPEM string   `json:"cert_pem"`
	KeyPEM  string   `json:"key_pem"`
}

// String keeps the key out of any accidental print.
func (c Cert) String() string { return fmt.Sprintf("cert%v", c.Names) }

// GoString does the same for %#v.
func (c Cert) GoString() string { return c.String() }

// SignIn is how one gateway signs people in: the node protocol's entry as the control plane
// sent it, less what only the agent needs, plus the addresses the agent resolved. The client
// secret and the keys exist only in memory in the gateway: never on disk there, never in a
// log line.
type SignIn struct {
	Gateway               string      `json:"gateway"`                // Gateway.Name
	Host                  string      `json:"host"`                   // the sign-in host; only the callback is served there
	Provider              string      `json:"provider"`               // the identity_provider object's name, for logs
	Issuer                string      `json:"issuer"`                 // compared with the ID token's iss, byte for byte
	ClientID              string      `json:"client_id"`              //
	ClientSecret          string      `json:"client_secret"`          // the value
	TokenAuth             string      `json:"token_auth"`             // "basic" | "post"
	AuthorizationEndpoint string      `json:"authorization_endpoint"` // https
	TokenEndpoint         string      `json:"token_endpoint"`         // https
	EndSessionEndpoint    string      `json:"end_session_endpoint"`   // "" when the provider has none
	Scopes                []string    `json:"scopes"`                 // includes "openid"
	Algs                  []string    `json:"algs"`                   // the ID token algorithms allowed
	JWKS                  string      `json:"jwks"`                   // the provider's public keys, as a JWK Set's JSON text
	CAPEM                 string      `json:"ca_pem"`                 // one more trusted root for the token endpoint, or ""
	NameClaim             string      `json:"name_claim"`             // "sub" | "preferred_username" | "email"
	SignedInForMs         int64       `json:"signed_in_for_ms"`       //
	Keys                  []SignInKey `json:"keys"`                   // the gateway keys, newest first: seal with the first, open with any
	TokenAddrs            []string    `json:"token_addrs"`            // the token endpoint's addresses, as the agent resolved them; the gateway dials only these
}

// SignInKey is one gateway key.
type SignInKey struct {
	ID  string `json:"id"`  // the sign-in-key secret's version, as text
	Key string `json:"key"` // 32 bytes, standard base64
}

// String keeps the client secret and the keys out of any accidental print.
func (s SignIn) String() string {
	return fmt.Sprintf("sign-in{gateway %s, host %s, provider %s, %d keys}", s.Gateway, s.Host, s.Provider, len(s.Keys))
}

// GoString does the same for %#v.
func (s SignIn) GoString() string { return s.String() }

// String keeps the key out of any accidental print.
func (k SignInKey) String() string { return "key " + k.ID }

// GoString does the same for %#v.
func (k SignInKey) GoString() string { return k.String() }

// Write sends one snapshot line.
func Write(w io.Writer, s *Snapshot) error {
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	_, err = w.Write(append(b, '\n'))
	return err
}

// Reader reads snapshot lines.
type Reader struct{ sc *bufio.Scanner }

// NewReader reads from r.
func NewReader(r io.Reader) *Reader {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64<<10), MaxLine)
	return &Reader{sc: sc}
}

// Next returns the next snapshot.
func (r *Reader) Next() (*Snapshot, error) {
	if !r.sc.Scan() {
		if err := r.sc.Err(); err != nil {
			return nil, err
		}
		return nil, io.EOF
	}
	var s Snapshot
	if err := json.Unmarshal(r.sc.Bytes(), &s); err != nil {
		return nil, err
	}
	return &s, nil
}

// Dial connects to the agent's socket.
func Dial(path string) (*net.UnixConn, error) {
	c, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, fmt.Errorf("dial %s: %w", path, err)
	}
	return c, nil
}
