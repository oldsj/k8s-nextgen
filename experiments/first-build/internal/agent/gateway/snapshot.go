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
}

// Gateway is one address the gateway listens on, 443 and 80, and its routes.
type Gateway struct {
	Name    string  `json:"name"`
	Address string  `json:"address"`
	Routes  []Route `json:"routes"`
}

// Route is one host and the instances it reaches.
type Route struct {
	Name     string    `json:"name"`
	Host     string    `json:"host"`
	Backends []Backend `json:"backends"`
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
