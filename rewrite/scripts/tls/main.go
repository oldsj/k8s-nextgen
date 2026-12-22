// Command tls tries ADR 0018 from outside, for scripts/tls.sh: that an endpoint offers one TLS
// version, one key exchange, one suite and one signature, and nothing else, and that its
// certificate is of the authority derived from the root key. Standard library only: the tested
// programs' TLS library has no part in the judging.
//
//	tls server -addr ADDR -pin PIN -root-key FILE -token-file FILE
//	tls client -- CLIENT...      runs CLIENT ADDR PIN PROTOCOL against servers of its own
//
// Every check prints one line. Exits 0 only when all hold.
package main

import (
	"bufio"
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"reflect"
	"slices"
	"strings"
	"time"
)

// What ADR 0018 allows between the cluster's own programs.
const (
	version   = 0x0304 // TLS 1.3
	group     = 0x11ed // SecP384r1MLKEM1024
	suite     = 0x1302 // TLS_AES_256_GCM_SHA384
	signature = 0x0503 // ecdsa_secp384r1_sha384

	serverName = "control-plane.nextgen.invalid"
	label      = "nextgen cluster authority, ECDSA P-384, 1"
)

var failed int

func check(name string, err error) {
	if err != nil {
		failed++
		fmt.Printf("FAIL  %s: %v\n", name, err)
		return
	}
	fmt.Printf("ok    %s\n", name)
}

// ---- A ClientHello by hand, so that any code point can be offered. ----

type offer struct {
	versions, groups, suites, signatures []uint16
	protocols                            []string
}

func ours() offer {
	return offer{[]uint16{version}, []uint16{group}, []uint16{suite}, []uint16{signature}, []string{"http/1.1"}}
}

func u16(v int) []byte { return binary.BigEndian.AppendUint16(nil, uint16(v)) }

func vec16(b []byte) []byte { return append(u16(len(b)), b...) }
func vec8(b []byte) []byte  { return append([]byte{byte(len(b))}, b...) }

func list(vs []uint16) []byte {
	var b []byte
	for _, v := range vs {
		b = binary.BigEndian.AppendUint16(b, v)
	}
	return b
}

// hello is the offer as records. It has no key share: a server that would go on asks for the one
// it wants (HelloRetryRequest), so its choice shows with no key exchange done here.
func (o offer) hello() []byte {
	var ext []byte
	add := func(id int, body []byte) { ext = append(append(ext, u16(id)...), vec16(body)...) }
	add(0, vec16(append([]byte{0}, vec16([]byte(serverName))...)))
	add(10, vec16(list(o.groups)))
	add(11, vec8([]byte{0}))
	add(13, vec16(list(o.signatures)))
	add(23, nil)
	add(0xff01, []byte{0})
	if len(o.protocols) > 0 {
		var names []byte
		for _, p := range o.protocols {
			names = append(names, vec8([]byte(p))...)
		}
		add(16, vec16(names))
	}
	if len(o.versions) > 0 { // none: a client of TLS 1.2, which has no such extension
		add(43, vec8(list(o.versions)))
		add(51, vec16(nil))
	}
	random := make([]byte, 64)
	rand.Read(random)
	body := u16(0x0303)
	body = append(body, random[:32]...)
	body = append(body, vec8(random[32:])...)
	body = append(body, vec16(list(o.suites))...)
	body = append(body, 1, 0)
	body = append(body, vec16(ext)...)
	message := append([]byte{1, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}, body...)
	var out []byte
	for len(message) > 0 {
		n := min(len(message), 1<<14)
		out = append(append(out, 22, 3, 1), vec16(message[:n])...)
		message = message[n:]
	}
	return out
}

// answer is what a server said to a hello: what it chose, or that it refused.
type answer struct {
	refused               bool
	alert                 byte
	version, suite, group uint16
}

func (a answer) String() string {
	if a.refused {
		return fmt.Sprintf("refused, alert %d", a.alert)
	}
	return fmt.Sprintf("took version %04x, suite %04x, group %04x", a.version, a.suite, a.group)
}

var retry, _ = hex.DecodeString("cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c")

func ask(addr string, o offer) (answer, error) {
	conn, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		return answer{}, err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := conn.Write(o.hello()); err != nil {
		return answer{}, err
	}
	head := make([]byte, 5)
	if _, err := io.ReadFull(conn, head); err != nil {
		return answer{}, fmt.Errorf("no answer: %w", err)
	}
	body := make([]byte, binary.BigEndian.Uint16(head[3:]))
	if _, err := io.ReadFull(conn, body); err != nil {
		return answer{}, err
	}
	switch {
	case head[0] == 21 && len(body) == 2 && body[0] == 2:
		return answer{refused: true, alert: body[1]}, nil
	case head[0] != 22 || len(body) < 44 || body[0] != 2:
		return answer{}, fmt.Errorf("neither an alert nor a ServerHello: %x", head)
	}
	a := answer{version: binary.BigEndian.Uint16(body[4:])}
	again := bytes.Equal(body[6:38], retry)
	rest := body[39+int(body[38]):]
	a.suite = binary.BigEndian.Uint16(rest)
	for ext := rest[5:]; len(ext) >= 4; {
		id, n := binary.BigEndian.Uint16(ext), int(binary.BigEndian.Uint16(ext[2:]))
		switch {
		case id == 43:
			a.version = binary.BigEndian.Uint16(ext[4:])
		case id == 51:
			a.group = binary.BigEndian.Uint16(ext[4:])
		}
		ext = ext[4+n:]
	}
	if !again && a.version == version {
		return a, errors.New("a ServerHello to a hello with no key share")
	}
	return a, nil
}

// others is every code point but one, in lists of at most n.
func others(but uint16, n int) [][]uint16 {
	var all []uint16
	for v := range 1 << 16 {
		if uint16(v) != but {
			all = append(all, uint16(v))
		}
	}
	return slices.Collect(slices.Chunk(all, n))
}

// refusesAll offers every other value of one part of the offer, the rest being right.
func refusesAll(addr string, lists [][]uint16, set func(*offer, []uint16)) error {
	for _, l := range lists {
		o := ours()
		set(&o, l)
		a, err := ask(addr, o)
		if err != nil {
			return fmt.Errorf("offered %04x to %04x: %w", l[0], l[len(l)-1], err)
		}
		if !a.refused {
			return fmt.Errorf("offered %04x to %04x: it %v", l[0], l[len(l)-1], a)
		}
	}
	return nil
}

func takes(addr string, o offer) error {
	a, err := ask(addr, o)
	if err == nil && (a != answer{version: version, suite: suite, group: group}) {
		err = fmt.Errorf("it %v", a)
	}
	return err
}

// ---- The authority, derived here from the root key, and never by the tested code. ----

func derive(rootKey string) (*ecdsa.PrivateKey, error) {
	root, err := hex.DecodeString(strings.TrimSpace(rootKey))
	if err != nil {
		return nil, err
	}
	seed, err := hkdf.Key(sha512.New384, root, nil, label, 48)
	if err != nil {
		return nil, err
	}
	return ecdsa.ParseRawPrivateKey(elliptic.P384(), seed)
}

func pinOf(spki []byte) string { return fmt.Sprintf("sha384:%x", sha512.Sum384(spki)) }

func pinOfKey(k *ecdsa.PrivateKey) string {
	spki, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		panic(err)
	}
	return pinOf(spki)
}

// issue makes a certificate for names, signed by the authority (which signs itself when it is
// nil), and its key.
func issue(authority *x509.Certificate, signer *ecdsa.PrivateKey, names ...string) (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	t := &x509.Certificate{SerialNumber: big.NewInt(2), NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), DNSNames: names,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	if authority == nil {
		authority = &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: t.NotBefore, NotAfter: t.NotAfter, IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	}
	root := authority.Raw
	if root == nil {
		if root, err = x509.CreateCertificate(rand.Reader, authority, authority, &signer.PublicKey, signer); err != nil {
			return tls.Certificate{}, err
		}
	}
	leaf, err := x509.CreateCertificate(rand.Reader, t, authority, &key.PublicKey, signer)
	return tls.Certificate{Certificate: [][]byte{leaf, root}, PrivateKey: key}, err
}

func verify(leaf, root *x509.Certificate, name string) error {
	roots := x509.NewCertPool()
	roots.AddCert(root)
	_, err := leaf.Verify(x509.VerifyOptions{Roots: roots, DNSName: name, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}})
	return err
}

// constrained holds the authority's own certificate to vouching for one name and no address, for
// a program that trusts it whole.
func constrained(root *x509.Certificate, key *ecdsa.PrivateKey) error {
	everywhere := []string{"0.0.0.0/0", "::/0"}
	var out []string
	for _, n := range root.ExcludedIPRanges {
		out = append(out, n.String())
	}
	switch {
	case !root.IsCA || root.MaxPathLen != 0 || !root.MaxPathLenZero:
		return errors.New("it may sign another authority")
	case root.KeyUsage != x509.KeyUsageCertSign:
		return errors.New("its key may do more than sign certificates")
	case !root.PermittedDNSDomainsCritical || !slices.Equal(root.PermittedDNSDomains, []string{serverName}):
		return fmt.Errorf("it may vouch for %v (critical: %v)", root.PermittedDNSDomains, root.PermittedDNSDomainsCritical)
	case !slices.Equal(out, everywhere):
		return fmt.Errorf("it shuts out the addresses %v and not %v", out, everywhere)
	}
	other, err := issue(root, key, "www.example.com")
	if err != nil {
		return err
	}
	leaf, err := x509.ParseCertificate(other.Certificate[0])
	if err != nil {
		return err
	}
	var invalid x509.CertificateInvalidError
	if err := verify(leaf, root, "www.example.com"); !errors.As(err, &invalid) || invalid.Reason != x509.CANotAuthorizedForThisName {
		return fmt.Errorf("its certificate for www.example.com: %v", err)
	}
	return nil
}

// tickets counts the resumption tickets a server gave.
type tickets struct{ n int }

func (t *tickets) Get(string) (*tls.ClientSessionState, bool) { return nil, false }
func (t *tickets) Put(_ string, s *tls.ClientSessionState) {
	if s != nil {
		t.n++
	}
}

// request sends one request over a whole handshake by Go's own TLS, and checks what it saw.
func request(addr, pin, token string, authority *ecdsa.PrivateKey, protocols ...string) error {
	given := &tickets{}
	conn, err := tls.Dial("tcp", addr, &tls.Config{
		MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{group}, ServerName: serverName, NextProtos: protocols,
		ClientSessionCache: given, InsecureSkipVerify: true,
		VerifyConnection: func(cs tls.ConnectionState) error {
			if len(cs.PeerCertificates) != 2 {
				return fmt.Errorf("%d certificates and not 2", len(cs.PeerCertificates))
			}
			leaf, root := cs.PeerCertificates[0], cs.PeerCertificates[1]
			key, isEC := leaf.PublicKey.(*ecdsa.PublicKey)
			switch {
			case cs.CipherSuite != suite || cs.CurveID != group:
				return fmt.Errorf("suite %04x, group %04x", cs.CipherSuite, uint16(cs.CurveID))
			case pinOf(root.RawSubjectPublicKeyInfo) != pin:
				return fmt.Errorf("the authority is %s", pinOf(root.RawSubjectPublicKeyInfo))
			case !isEC || key.Curve != elliptic.P384() || leaf.SignatureAlgorithm != x509.ECDSAWithSHA384:
				return errors.New("the certificate is not P-384 signed with SHA-384")
			case !slices.Equal(leaf.DNSNames, []string{serverName}) || len(leaf.IPAddresses) > 0:
				return fmt.Errorf("the certificate is for %v %v", leaf.DNSNames, leaf.IPAddresses)
			case time.Until(leaf.NotAfter) > 8*24*time.Hour:
				return fmt.Errorf("the certificate lives until %s", leaf.NotAfter)
			}
			if err := constrained(root, authority); err != nil {
				return fmt.Errorf("the authority's certificate: %w", err)
			}
			return verify(leaf, root, serverName)
		},
	})
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	fmt.Fprintf(conn, "GET /v1/status HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nConnection: close\r\n\r\n", addr, token)
	reply, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		return err
	}
	io.Copy(io.Discard, reply.Body)
	if reply.StatusCode != http.StatusOK {
		return fmt.Errorf("the API answered %s", reply.Status)
	}
	if given.n > 0 {
		return fmt.Errorf("the server gave %d tickets", given.n)
	}
	return nil
}

// otherProtocol needs a whole handshake: a server judges the protocol only once it has a key share.
func otherProtocol(addr string) error {
	conn, err := tls.Dial("tcp", addr, &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{group},
		NextProtos: []string{"h2", "ng-other/1"}, InsecureSkipVerify: true})
	if err == nil {
		conn.Close()
		return errors.New("it took one of h2 and ng-other/1, or none")
	}
	if !strings.Contains(err.Error(), "no application protocol") {
		return err
	}
	return nil
}

func plain(addr string) error {
	conn, err := net.Dial("tcp", addr)
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	fmt.Fprintf(conn, "GET /v1/status HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", addr)
	got, _ := io.ReadAll(conn)
	if bytes.Contains(got, []byte("HTTP")) {
		return fmt.Errorf("it answered %.40q", got)
	}
	return nil
}

func silent(addr string) error {
	conn, err := net.Dial("tcp", addr)
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(20 * time.Second))
	if _, err = io.ReadAll(conn); err != nil {
		return fmt.Errorf("still open: %w", err)
	}
	return nil
}

// crowd fills every place there is for a handshake from one address, and then asks from another.
func crowd(addr string) error {
	from := func(ip string) net.Dialer {
		return net.Dialer{Timeout: 3 * time.Second, LocalAddr: &net.TCPAddr{IP: net.ParseIP(ip)}}
	}
	silent := from("127.0.0.2")
	for range 600 {
		conn, err := silent.Dial("tcp", addr)
		if err != nil {
			return fmt.Errorf("a silent connection: %w", err)
		}
		defer conn.Close()
	}
	other := from("127.0.0.3")
	conn, err := tls.DialWithDialer(&other, "tcp", addr, &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{group},
		NextProtos: []string{"http/1.1"}, InsecureSkipVerify: true})
	if err != nil {
		return fmt.Errorf("with 600 silent connections open from one address, another address: %w", err)
	}
	return conn.Close()
}

func server(args []string) error {
	fs := flag.NewFlagSet("server", flag.ExitOnError)
	addr := fs.String("addr", "", "the endpoint")
	pin := fs.String("pin", "", "the pin the server printed")
	rootKey := fs.String("root-key", "", "the root key's file")
	tokenFile := fs.String("token-file", "", "a root token's file")
	fs.Parse(args)
	key, err := os.ReadFile(*rootKey)
	if err != nil {
		return err
	}
	token, err := os.ReadFile(*tokenFile)
	if err != nil {
		return err
	}
	authority, err := derive(string(key))
	if err != nil {
		return err
	}
	quiet := make(chan error, 1)
	go func() { quiet <- silent(*addr) }()

	if want := pinOfKey(authority); *pin != want {
		err = fmt.Errorf("it printed %s; the root key gives %s", *pin, want)
	}
	check("the printed pin is of the key derived from the root key", err)
	check("the one offer is taken", takes(*addr, ours()))
	all := ours()
	all.versions = []uint16{0x0303, 0x0302, 0x0301, version}
	all.groups = []uint16{0x11ec, 0x001d, 0x0017, 0x11eb, 0x0018, 0x0019, 0x0100, 0x0202, group}
	all.suites = []uint16{0x1301, 0x1303, 0xc02c, 0xc030, 0x009d, 0x002f, suite}
	all.signatures = []uint16{0x0403, 0x0804, 0x0807, 0x0603, 0x0906, 0x0401, signature}
	check("of everything common, the same is chosen", takes(*addr, all))

	// Each part alone, every other code point there is.
	check("no other key exchange, of 65535", refusesAll(*addr, others(group, 4000), func(o *offer, l []uint16) { o.groups = l }))
	check("no other suite, of 65535", refusesAll(*addr, others(suite, 4000), func(o *offer, l []uint16) { o.suites = l }))
	check("no other signature, of 65535", refusesAll(*addr, others(signature, 4000), func(o *offer, l []uint16) { o.signatures = l }))
	check("no other version, of 65535", refusesAll(*addr, others(version, 127), func(o *offer, l []uint16) { o.versions = l }))
	check("no TLS 1.2, asked in its own way", refusesAll(*addr, [][]uint16{{0xc02c, 0xc02b, 0xc024, 0x1302}}, func(o *offer, l []uint16) {
		o.versions, o.suites, o.groups = nil, l, []uint16{0x0018, 0x0017, group}
	}))
	check("no other protocol", otherProtocol(*addr))
	check("a request, the certificate, its authority's limits, no ticket", request(*addr, *pin, strings.TrimSpace(string(token)), authority, "http/1.1"))
	check("a request that names no protocol", request(*addr, *pin, strings.TrimSpace(string(token)), authority))
	check("no HTTP without TLS", plain(*addr))
	check("a peer that says nothing is let go", <-quiet)
	check("600 silent peers at one address do not shut out another", crowd(*addr))
	return nil
}

// ---- Our client, against servers it must and must not trust. ----

// seen is what one ClientHello offers.
type seen struct {
	Versions, Groups, Shares, Suites, Signatures []uint16
	Protocols                                    []string
	Name                                         string
}

func read16(b []byte) (vs []uint16) {
	for ; len(b) >= 2; b = b[2:] {
		vs = append(vs, binary.BigEndian.Uint16(b))
	}
	return vs
}

func parse(m []byte) (s seen, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("a ClientHello cut short: %v", r)
		}
	}()
	b := m[4+2+32:]
	b = b[1+int(b[0]):]
	n := int(binary.BigEndian.Uint16(b))
	s.Suites = read16(b[2 : 2+n])
	b = b[2+n:]
	b = b[1+int(b[0])+2:]
	for len(b) > 0 {
		id, n := binary.BigEndian.Uint16(b), int(binary.BigEndian.Uint16(b[2:]))
		body := b[4 : 4+n]
		b = b[4+n:]
		switch id {
		case 0:
			s.Name = string(body[5:])
		case 10:
			s.Groups = read16(body[2:])
		case 13:
			s.Signatures = read16(body[2:])
		case 16:
			for p := body[2:]; len(p) > 0; p = p[1+int(p[0]):] {
				s.Protocols = append(s.Protocols, string(p[1:1+int(p[0])]))
			}
		case 43:
			s.Versions = read16(body[1:])
		case 51:
			for p := body[2:]; len(p) > 0; p = p[4+int(binary.BigEndian.Uint16(p[2:])):] {
				s.Shares = append(s.Shares, binary.BigEndian.Uint16(p))
			}
		}
	}
	return s, nil
}

// offered runs the client against a socket that only listens, and reads its hello.
func offered(client []string) error {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer l.Close()
	cmd := exec.Command(client[0], append(client[1:], l.Addr().String(), "sha384:"+strings.Repeat("0", 96), "ng-node/1")...)
	if err := cmd.Start(); err != nil {
		return err
	}
	defer cmd.Wait()
	conn, err := l.Accept()
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	var message []byte
	for len(message) < 4 || len(message) < 4+(int(message[1])<<16|int(message[2])<<8|int(message[3])) {
		head := make([]byte, 5)
		if _, err := io.ReadFull(conn, head); err != nil {
			return err
		}
		body := make([]byte, binary.BigEndian.Uint16(head[3:]))
		if _, err := io.ReadFull(conn, body); err != nil {
			return err
		}
		message = append(message, body...)
	}
	got, err := parse(message)
	if err != nil {
		return err
	}
	// 0x00ff is no suite: it says that TLS 1.2's renegotiation is understood.
	got.Suites = slices.DeleteFunc(got.Suites, func(s uint16) bool { return s == 0x00ff })
	want := seen{[]uint16{version}, []uint16{group}, []uint16{group}, []uint16{suite}, []uint16{signature}, []string{"ng-node/1"}, serverName}
	if !reflect.DeepEqual(got, want) {
		return fmt.Errorf("it offers %+x", got)
	}
	return nil
}

// against runs the client on a server by Go's own TLS, and wants its exit code.
func against(client []string, config *tls.Config, pin string, want int) error {
	config.NextProtos = []string{"http/1.1"}
	l, err := tls.Listen("tcp", "127.0.0.1:0", config)
	if err != nil {
		return err
	}
	defer l.Close()
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				line, _ := bufio.NewReader(conn).ReadString('\n')
				fmt.Fprintf(conn, "heard %s", line)
			}()
		}
	}()
	cmd := exec.Command(client[0], append(client[1:], l.Addr().String(), pin, "http/1.1")...)
	cmd.Stdin = strings.NewReader("hello\n")
	var out, errs bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errs
	cmd.Run()
	code := cmd.ProcessState.ExitCode()
	if code != want || (code == 0) != (out.String() == "heard hello\n") {
		return fmt.Errorf("exit %d and not %d, output %q, %s", code, want, &out, strings.TrimSpace(errs.String()))
	}
	return nil
}

func client(args []string) error {
	if len(args) > 0 && args[0] == "--" {
		args = args[1:]
	}
	if len(args) == 0 {
		return errors.New("client needs the client's command")
	}
	authority, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return err
	}
	pin := pinOfKey(authority)
	good, err := issue(nil, authority, serverName)
	if err != nil {
		return err
	}
	elsewhere, err := issue(nil, authority, "another.nextgen.invalid")
	if err != nil {
		return err
	}
	right := func(c tls.Certificate) *tls.Config {
		return &tls.Config{Certificates: []tls.Certificate{c}, CurvePreferences: []tls.CurveID{group}}
	}
	check("our client offers one of each", offered(args))
	check("our client takes the pinned authority's server", against(args, right(good), pin, 0))
	check("our client refuses another authority", against(args, right(good), "sha384:"+strings.Repeat("0", 96), 3))
	check("our client refuses another name", against(args, right(elsewhere), pin, 1))
	common := right(good)
	common.CurvePreferences = []tls.CurveID{tls.X25519MLKEM768, tls.X25519, tls.CurveP256, tls.CurveP384}
	check("our client refuses the common key exchanges", against(args, common, pin, 1))
	older := right(good)
	older.MaxVersion = tls.VersionTLS12
	check("our client refuses TLS 1.2", against(args, older, pin, 1))
	return nil
}

func main() {
	run := map[string]func([]string) error{"server": server, "client": client}
	if len(os.Args) < 2 || run[os.Args[1]] == nil {
		fmt.Fprintln(os.Stderr, "usage: tls server -addr ADDR -pin PIN -root-key FILE -token-file FILE\n       tls client -- CLIENT...")
		os.Exit(2)
	}
	if err := run[os.Args[1]](os.Args[2:]); err != nil {
		fmt.Fprintln(os.Stderr, "tls:", err)
		os.Exit(1)
	}
	if failed > 0 {
		os.Exit(1)
	}
}
