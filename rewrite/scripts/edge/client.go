package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/cookiejar"
	"strings"
	"time"
)

// Certificates, from an authority of the judge's own.

type authority struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	pool *x509.CertPool
}

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func newAuthority() *authority {
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	t := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "edge test"}, NotBefore: time.Now().Add(-time.Hour),
		NotAfter: time.Now().Add(24 * time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	cert := must(x509.ParseCertificate(must(x509.CreateCertificate(rand.Reader, t, t, &key.PublicKey, key))))
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	return &authority{cert, key, pool}
}

var serial = int64(1)

func (a *authority) issue(id string, rsaKey bool, names ...string) certificate {
	var public, private any
	if rsaKey {
		k := must(rsa.GenerateKey(rand.Reader, 2048))
		public, private = &k.PublicKey, k
	} else {
		k := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
		public, private = &k.PublicKey, k
	}
	serial++
	t := &x509.Certificate{SerialNumber: big.NewInt(serial), DNSNames: names, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(12 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der := must(x509.CreateCertificate(rand.Reader, t, a.cert, public, a.key))
	return certificate{ID: id, Chain: []string{hex.EncodeToString(der)}, Key: hex.EncodeToString(must(x509.MarshalPKCS8PrivateKey(private)))}
}

// net is how the judge reaches a gateway.
type reach struct {
	pool *x509.CertPool
	at   string // the gateway's address
	from string // the client's, or none
}

func (r reach) by(from string) reach { r.from = from; return r }

func (r reach) tcp(port string) (net.Conn, error) {
	d := net.Dialer{Timeout: 5 * time.Second}
	if r.from != "" {
		d.LocalAddr = &net.TCPAddr{IP: net.ParseIP(r.from)}
	}
	return d.Dial("tcp", net.JoinHostPort(r.at, port))
}

func (r reach) tls(host string, alpn ...string) (*tls.Conn, error) {
	return r.offer(&tls.Config{ServerName: host, NextProtos: alpn})
}

func (r reach) offer(c *tls.Config) (*tls.Conn, error) {
	c.RootCAs = r.pool
	raw, err := r.tcp("443")
	if err != nil {
		return nil, err
	}
	raw.SetDeadline(time.Now().Add(15 * time.Second))
	t := tls.Client(raw, c)
	if err := t.Handshake(); err != nil {
		raw.Close()
		return nil, err
	}
	raw.SetDeadline(time.Time{})
	return t, nil
}

// browser is a client with a cookie jar that follows nothing by itself.
func (r reach) browser(h2 bool) *http.Client {
	t := &http.Transport{ForceAttemptHTTP2: h2, TLSClientConfig: &tls.Config{RootCAs: r.pool}, MaxIdleConnsPerHost: 100,
		DialContext: func(_ context.Context, _, addr string) (net.Conn, error) {
			_, port, _ := net.SplitHostPort(addr)
			return r.tcp(port)
		}}
	if !h2 {
		t.TLSClientConfig.NextProtos = []string{"http/1.1"}
	}
	return &http.Client{Transport: t, Jar: must(cookiejar.New(nil)), Timeout: 120 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
}

type got struct {
	status int
	body   string
	header http.Header
	proto  string
}

func fetch(c *http.Client, method, url string, body io.Reader, headers ...string) (got, error) {
	req, err := http.NewRequest(method, url, body)
	if err != nil {
		return got{}, err
	}
	for i := 0; i+1 < len(headers); i += 2 {
		req.Header[headers[i]] = append(req.Header[headers[i]], headers[i+1])
	}
	resp, err := c.Do(req)
	if err != nil {
		return got{}, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	return got{resp.StatusCode, string(b), resp.Header, resp.Proto}, err
}

// status asks and holds the answer to a status.
func status(c *http.Client, url string, want int, headers ...string) error {
	g, err := fetch(c, "GET", url, nil, headers...)
	if err != nil {
		return err
	}
	if g.status != want {
		return fmt.Errorf("want %d, got %d %.80q", want, g.status, g.body)
	}
	return nil
}

// say sends these bytes to a host and reads the statuses that come until the connection closes
// or nothing comes for the wait. closed says which.
func (r reach) say(host, bytes string, wait time.Duration) (statuses []int, closed bool, err error) {
	c, err := r.tls(host, "http/1.1")
	if err != nil {
		return nil, false, err
	}
	defer c.Close()
	return exchange(c, bytes, wait)
}

func exchange(c net.Conn, bytes string, wait time.Duration) (statuses []int, closed bool, err error) {
	go io.WriteString(c, bytes) // a refusal may come before all is taken
	in := bufio.NewReader(c)
	for {
		c.SetReadDeadline(time.Now().Add(wait))
		resp, err := http.ReadResponse(in, nil)
		if err != nil {
			var late net.Error
			return statuses, !(errors.As(err, &late) && late.Timeout()), nil
		}
		if _, err := io.Copy(io.Discard, resp.Body); err != nil {
			return statuses, true, err
		}
		statuses = append(statuses, resp.StatusCode)
	}
}

// socket opens a WebSocket and leaves it to the caller.
func (r reach) socket(host, path string, headers ...string) (*tls.Conn, *bufio.Reader, int, error) {
	c, err := r.tls(host, "http/1.1")
	if err != nil {
		return nil, nil, 0, err
	}
	extra := ""
	for i := 0; i+1 < len(headers); i += 2 {
		extra += headers[i] + ": " + headers[i+1] + "\r\n"
	}
	fmt.Fprintf(c, "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n%s\r\n", path, host, extra)
	in := bufio.NewReader(c)
	c.SetReadDeadline(time.Now().Add(10 * time.Second))
	resp, err := http.ReadResponse(in, nil)
	if err != nil {
		c.Close()
		return nil, nil, 0, err
	}
	if resp.StatusCode != 101 {
		c.Close()
		return nil, nil, resp.StatusCode, nil
	}
	if a := resp.Header.Get("Sec-WebSocket-Accept"); a != "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" {
		c.Close()
		return nil, nil, 0, fmt.Errorf("a 101 with the accept value %q", a)
	}
	return c, in, 101, nil
}

// echoes sends bytes on an open WebSocket and wants them back.
func echoes(c net.Conn, in *bufio.Reader, n int) error {
	c.SetDeadline(time.Now().Add(10 * time.Second))
	out := make([]byte, n)
	rand.Read(out)
	go c.Write(out)
	back := make([]byte, n)
	if _, err := io.ReadFull(in, back); err != nil {
		return err
	}
	if !bytes.Equal(out, back) {
		return errors.New("other bytes came back")
	}
	return nil
}

// closes waits for a connection to end and says how long that took.
func closes(c net.Conn, in io.Reader, within time.Duration) (time.Duration, error) {
	from := time.Now()
	c.SetReadDeadline(from.Add(within))
	_, err := io.Copy(io.Discard, in)
	var late net.Error
	if errors.As(err, &late) && late.Timeout() {
		return within, fmt.Errorf("still open after %v", within)
	}
	return time.Since(from), nil
}

// HTTP/2 frames by hand, for what a library will not send.

type field struct{ name, value string }

func hpack(fields []field) []byte {
	var b []byte
	str := func(s string) {
		if n := len(s); n < 127 {
			b = append(b, byte(n))
		} else {
			b = append(b, 127)
			for n -= 127; ; n >>= 7 {
				if n < 128 {
					b = append(b, byte(n))
					break
				}
				b = append(b, byte(n&127|128))
			}
		}
		b = append(b, s...)
	}
	for _, f := range fields {
		b = append(b, 0)
		str(f.name)
		str(f.value)
	}
	return b
}

func h2frame(kind, flags byte, stream uint32, payload []byte) []byte {
	b := []byte{byte(len(payload) >> 16), byte(len(payload) >> 8), byte(len(payload)), kind, flags}
	return append(binary.BigEndian.AppendUint32(b, stream), payload...)
}

type h2conn struct {
	*tls.Conn
	in *bufio.Reader
}

// h2 opens a connection with these settings in pairs.
func (r reach) h2(host string, settings ...uint32) (*h2conn, error) {
	c, err := r.tls(host, "h2")
	if err != nil {
		return nil, err
	}
	if p := c.ConnectionState().NegotiatedProtocol; p != "h2" {
		return nil, fmt.Errorf("it chose %q", p)
	}
	var s []byte
	for i := 0; i+1 < len(settings); i += 2 {
		s = binary.BigEndian.AppendUint32(binary.BigEndian.AppendUint16(s, uint16(settings[i])), settings[i+1])
	}
	c.Write(append([]byte("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"), h2frame(4, 0, 0, s)...))
	return &h2conn{c, bufio.NewReader(c)}, nil
}

// ask sends headers, in more frames than one if they are long, that end the request.
func (c *h2conn) ask(stream uint32, fields ...field) error {
	block, kind, flags := hpack(fields), byte(1), byte(1)
	var out []byte
	for {
		n := min(len(block), 16<<10)
		if n == len(block) {
			flags |= 4
		}
		out = append(out, h2frame(kind, flags, stream, block[:n])...)
		block, kind, flags = block[n:], 9, 0
		if len(block) == 0 {
			_, err := c.Write(out)
			return err
		}
	}
}

func (c *h2conn) frame(within time.Duration) (kind, flags byte, stream uint32, payload []byte, err error) {
	c.SetReadDeadline(time.Now().Add(within))
	var h [9]byte
	if _, err = io.ReadFull(c.in, h[:]); err != nil {
		return
	}
	payload = make([]byte, int(h[0])<<16|int(h[1])<<8|int(h[2]))
	_, err = io.ReadFull(c.in, payload)
	kind, flags, stream = h[3], h[4], binary.BigEndian.Uint32(h[5:])&(1<<31-1)
	if kind == 4 && flags&1 == 0 {
		c.Write(h2frame(4, 1, 0, nil))
	}
	if kind == 6 && flags&1 == 0 {
		c.Write(h2frame(6, 1, 0, payload))
	}
	return
}

// answer is the first stream's end: its status, "reset", or "gone" for the whole connection.
func (c *h2conn) answer() string {
	for {
		kind, _, _, payload, err := c.frame(10 * time.Second)
		switch {
		case err != nil:
			return "gone"
		case kind == 1:
			return statusOf(payload)
		case kind == 3:
			return "reset"
		case kind == 7:
			return "gone"
		}
	}
}

// statusOf reads `:status`, which is a header block's first field.
func statusOf(b []byte) string {
	for len(b) > 0 && b[0]&0xe0 == 0x20 { // the table's size
		b = b[1:]
	}
	if known := map[byte]string{0x88: "200", 0x89: "204", 0x8a: "206", 0x8b: "304", 0x8c: "400", 0x8d: "404", 0x8e: "500"}[b[0]]; known != "" {
		return known
	}
	b = b[1:]
	n := int(b[0] & 127)
	if b[0]&128 == 0 {
		return string(b[1 : 1+n])
	}
	var bits strings.Builder
	for _, x := range b[1 : 1+n] {
		fmt.Fprintf(&bits, "%08b", x)
	}
	s, out := bits.String(), ""
	for len(out) < 3 {
		if v := strings.Index("00000 00001 00010", s[:5]); s[:3] == "000" && v >= 0 {
			out, s = out+string(rune('0'+v/6)), s[5:]
		} else {
			var v int
			fmt.Sscanf(s[:6], "%b", &v)
			out, s = out+string(rune('3'+v-0b011001)), s[6:]
		}
	}
	return out
}

// get is a plain request's fields, with others after.
func get(host, path string, more ...field) []field {
	return append([]field{{":method", "GET"}, {":scheme", "https"}, {":authority", host}, {":path", path}}, more...)
}
