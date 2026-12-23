package main

import (
	"bufio"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// confinement: what the program refuses to be started as.
func confinement() {
	run := func(args ...string) (string, error) {
		out, err := exec.Command(args[0], args[1:]...).CombinedOutput()
		return string(out), err
	}
	refused := func(words string, args ...string) error {
		out, err := run(args...)
		if err == nil || !strings.Contains(out, words) {
			return fmt.Errorf("%v: %q", err, out)
		}
		return nil
	}
	gw := []string{binary_, "gateway", "--socket", "/nowhere"}
	check("it does not start as root", refused("does not run as root", gw...))
	id := fmt.Sprint(uid)
	check("it does not start with a capability", refused("does not run with a capability",
		append([]string{"setpriv", "--reuid", id, "--regid", id, "--clear-groups", "--inh-caps=+net_bind_service", "--ambient-caps=+net_bind_service"}, gw...)...))
	check("it does not start with too few files", refused("raise LimitNOFILE",
		append([]string{"prlimit", "--nofile=1024:4096", "setpriv", "--reuid", id, "--regid", id, "--clear-groups"}, gw...)...))
}

// confined: what the running process holds, as the kernel says.
func (w *world) confined() {
	pid := w.edge1.cmd.Process.Pid
	check("it holds no capability and can gain none", errors.Join(
		wants("CapPrm", "0000000000000000", w.edge1.status("CapPrm")), wants("CapEff", "0000000000000000", w.edge1.status("CapEff")),
		wants("CapBnd", "0000000000000000", w.edge1.status("CapBnd")), wants("NoNewPrivs", 1, w.edge1.status("NoNewPrivs"))))
	tasks, _ := os.ReadDir(fmt.Sprintf("/proc/%d/task", pid))
	var err error
	for _, t := range tasks {
		b, _ := os.ReadFile(fmt.Sprintf("/proc/%d/task/%s/status", pid, t.Name()))
		if !strings.Contains(string(b), "Seccomp:\t2") {
			err = fmt.Errorf("thread %s has none", t.Name())
		}
	}
	check(fmt.Sprintf("each of its %d threads is under the system-call filter", len(tasks)), err)
	fds, _ := os.ReadDir(fmt.Sprintf("/proc/%d/fd", pid))
	err = nil
	for _, f := range fds {
		at, _ := os.Readlink(fmt.Sprintf("/proc/%d/fd/%s", pid, f.Name()))
		if !strings.HasPrefix(at, "socket:") && !strings.HasPrefix(at, "anon_inode:") && !strings.HasPrefix(at, "pipe:") && at != "/dev/null" {
			err = fmt.Errorf("it holds %s open", at)
		}
	}
	check("it holds no file open", err)
}

// offers: the public's TLS, tried from outside.
func (w *world) offers() {
	try := func(c *tls.Config) (tls.ConnectionState, error) {
		c.ServerName = "a.test"
		if c.CipherSuites != nil && c.MaxVersion == 0 {
			c.MaxVersion = tls.VersionTLS12
		}
		conn, err := w.in.offer(c)
		if err != nil {
			return tls.ConnectionState{}, err
		}
		defer conn.Close()
		return conn.ConnectionState(), nil
	}
	var took, not []string
	for _, v := range []uint16{tls.VersionTLS10, tls.VersionTLS11, tls.VersionTLS12, tls.VersionTLS13} {
		if _, err := try(&tls.Config{MinVersion: v, MaxVersion: v}); err == nil {
			took = append(took, tls.VersionName(v))
		} else {
			not = append(not, tls.VersionName(v))
		}
	}
	check("TLS 1.3 and 1.2, and nothing older", errors.Join(wants("taken", []string{"TLS 1.2", "TLS 1.3"}, took), wants("refused", []string{"TLS 1.0", "TLS 1.1"}, not)))

	took = nil
	for _, g := range []tls.CurveID{tls.X25519MLKEM768, tls.X25519, tls.CurveP256, tls.CurveP384, tls.CurveP521, tls.SecP256r1MLKEM768, tls.SecP384r1MLKEM1024} {
		if _, err := try(&tls.Config{CurvePreferences: []tls.CurveID{g}}); err == nil {
			took = append(took, g.String())
		}
	}
	check("the hybrid, X25519, P-256 and P-384, and no other of seven key exchanges", wants("taken", "[X25519MLKEM768 X25519 CurveP256 CurveP384]", took))
	s, err := try(&tls.Config{})
	check("a client that has the hybrid gets it, with TLS 1.3", errors.Join(err, wants("chosen", "TLS 1.3 X25519MLKEM768", tls.VersionName(s.Version)+" "+s.CurveID.String())))

	took = nil
	for _, suite := range append(tls.CipherSuites(), tls.InsecureCipherSuites()...) {
		if slices.Contains(suite.SupportedVersions, tls.VersionTLS12) {
			if _, err := try(&tls.Config{CipherSuites: []uint16{suite.ID}, MinVersion: tls.VersionTLS10}); err == nil {
				took = append(took, strings.TrimPrefix(suite.Name, "TLS_ECDHE_ECDSA_WITH_"))
			}
		}
	}
	slices.Sort(took)
	check("in TLS 1.2 the three suites with forward secrecy and AEAD, and no other Go knows",
		wants("taken", "[AES_128_GCM_SHA256 AES_256_GCM_SHA384 CHACHA20_POLY1305_SHA256]", took))
	check("an RSA certificate is served to TLS 1.3 and 1.2", errors.Join(func() error {
		for _, v := range []uint16{tls.VersionTLS12, tls.VersionTLS13} {
			c, err := w.in.offer(&tls.Config{ServerName: "r.test", MaxVersion: v})
			if err != nil {
				return err
			}
			c.Close()
		}
		return nil
	}()))
	for _, c := range []struct{ what, name string }{{"no name", ""}, {"an unknown name", "nosuch.test"}, {"a route with no certificate", "uncertified.test"}, {"a name under a wildcard with no route", "y.w.test"}} {
		raw, err := w.in.tcp("443")
		if err == nil {
			raw.SetDeadline(time.Now().Add(5 * time.Second))
			err = tls.Client(raw, &tls.Config{ServerName: c.name, InsecureSkipVerify: true}).Handshake()
			raw.Close()
			if err == nil {
				err = errors.New("the handshake was done")
			} else {
				err = nil
			}
		}
		check("the handshake is refused for "+c.what, err)
	}
	_, err = w.in.tls("a.test", "h3")
	check("a client with no protocol of ours is refused", unless(err))
}

func unless(err error) error {
	if err == nil {
		return errors.New("it was taken")
	}
	return nil
}

// proxy: what a well-behaved client sees.
func (w *world) proxy() {
	h1, h2 := w.in.browser(false), w.in.browser(true)
	for _, c := range []struct {
		name, proto string
		by          *http.Client
	}{{"HTTP/1.1", "HTTP/1.1", h1}, {"HTTP/2", "HTTP/2.0", h2}} {
		g, err := fetch(c.by, "GET", "https://a.test/", nil)
		check(c.name+" is served", errors.Join(err, wants("the answer", "200 ok\n "+c.proto, fmt.Sprint(g.status, " ", g.body, " ", g.proto))))
		g, err = fetch(c.by, "POST", "https://a.test/echo", strings.NewReader(strings.Repeat("x", 3<<20)))
		check(c.name+": a body of 3 MiB arrives", errors.Join(err, wants("the answer", "3145728 <nil> map[]", g.body)))
		g, err = fetch(c.by, "POST", "https://a.test/echo", io.MultiReader(strings.NewReader(strings.Repeat("y", 1<<20)), strings.NewReader("z")))
		check(c.name+": and one of no known length", errors.Join(err, wants("the answer", "1048577 <nil> map[]", g.body)))
		g, err = fetch(c.by, "GET", "https://a.test/length?n=5000000", nil)
		check(c.name+": an answer keeps its length", errors.Join(err, wants("bytes", "5000000 5000000", fmt.Sprint(len(g.body), " ", g.header.Get("Content-Length")))))
		g, err = fetch(c.by, "HEAD", "https://a.test/length?n=5000000", nil)
		check(c.name+": HEAD has the length and no body", errors.Join(err, wants("bytes", "0 5000000", fmt.Sprint(len(g.body), " ", g.header.Get("Content-Length")))))
		_, err = fetch(c.by, "GET", "https://a.test/short", nil)
		check(c.name+": an answer the app broke off is not passed for a whole one", unless(err))
		begun := time.Now()
		req, _ := http.NewRequest("GET", "https://a.test/events?n=10", nil)
		resp, err := c.by.Do(req)
		if err == nil {
			_, err = resp.Body.Read(make([]byte, 100))
			if d := time.Since(begun); err == nil && d > 500*time.Millisecond {
				err = fmt.Errorf("the first event came after %v", d)
			}
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
		check(c.name+": events come as they are sent", err)
	}
	check("one certificate serves two names, each with its route", errors.Join(status(h1, "https://x.w.test/", 200), status(h1, "https://half.w.test/", 200)))
	check("Host differs from the TLS name: 421", errors.Join(hostIs(h1, "b.test", 421), hostIs(h2, "b.test", 421)))
	check("Host with a port, or in capitals, is the same host", errors.Join(hostIs(h1, "a.test:443", 200), hostIs(h1, "A.Test", 200)))

	g, err := fetch(h1, "GET", "http://a.test/x?y=1", nil)
	check("port 80 sends to 443", errors.Join(err, wants("the answer", "308 https://a.test/x?y=1", fmt.Sprint(g.status, " ", g.header.Get("Location")))))
	check("and answers nothing else", status(h1, "http://nosuch.test/", 404))

	from := time.Now()
	err = status(h1, "https://asleep.w.test/", 503)
	if d := time.Since(from); err == nil && d > 200*time.Millisecond {
		err = fmt.Errorf("after %v", d)
	}
	check("no instance that answers: 503 at once", err)
	check("an instance that takes no connection: 503", status(h1, "https://dead.w.test/", 503))
	err = nil
	for range 10 {
		err = errors.Join(err, status(h1, "https://half.w.test/", 200))
	}
	check("the next instance is asked when one takes no connection", err)
	check("an app that leaves HTTP unasked: 502", status(h1, "https://a.test/unasked", 502))

	c, err := w.in.tls("a.test", "http/1.1")
	if err == nil {
		statuses, _, _ := exchange(c, "GET / HTTP/1.1\r\nHost: a.test\r\n\r\nPOST /echo HTTP/1.1\r\nHost: a.test\r\nContent-Length: 3\r\n\r\nabcGET / HTTP/1.1\r\nHost: a.test\r\n\r\n", time.Second)
		c.Close()
		err = wants("statuses", "[200 200 200]", statuses)
	}
	check("requests sent in one go are answered in order", err)
	s, closed, err := w.in.say("a.test", "POST /echo HTTP/1.1\r\nHost: a.test\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: a.test\r\n\r\n", time.Second)
	check("after a body in chunks the connection ends", errors.Join(err, wants("statuses", "[200] true", fmt.Sprint(s, closed)), w.unsmuggled()))
}

func hostIs(c *http.Client, host string, want int) error {
	req, _ := http.NewRequest("GET", "https://a.test/", nil)
	req.Host = host
	resp, err := c.Do(req)
	if err != nil {
		return err
	}
	resp.Body.Close()
	return wants("Host "+host, want, resp.StatusCode)
}

// unsmuggled: no request reached an app that no client was let to send.
func (w *world) unsmuggled() error {
	if n := w.app.count("/smuggled"); n != 0 {
		return fmt.Errorf("%d smuggled requests reached the app", n)
	}
	return nil
}

// sockets: WebSockets.
func (w *world) sockets() {
	c, in, s, err := w.in.socket("a.test", "/ws")
	if err = errors.Join(err, wants("status", 101, s)); err == nil {
		err = errors.Join(echoes(c, in, 5), echoes(c, in, 1<<20))
		c.Close()
	}
	check("a WebSocket carries bytes both ways", err)
	_, _, s, err = w.in.socket("a.test", "/ws-wrong")
	check("an app's 101 with the wrong accept value: 502", errors.Join(err, wants("status", 502, s)))
	_, _, s, err = w.in.socket("a.test", "/ws-never")
	check("an app that is no WebSocket gives its own answer", errors.Join(err, wants("status", 200, s)))
	ws := "GET /ws HTTP/1.1\r\nHost: a.test\r\nConnection: Upgrade\r\n"
	before := w.app.count("/ws")
	for name, lines := range map[string]string{
		"h2c":                         "Upgrade: h2c\r\nHTTP2-Settings: AAMAAABkAAQAoAAAAAIAAAAA\r\n",
		"two protocols":               "Upgrade: websocket, h2c\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
		"a WebSocket with no key":     "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n",
		"a WebSocket with a bad key":  "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: AA==\r\n",
		"a WebSocket of another age":  "Upgrade: websocket\r\nSec-WebSocket-Version: 8\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
		"a WebSocket that has a body": "Upgrade: websocket\r\nContent-Length: 3\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
	} {
		s, closed, err := w.in.say("a.test", ws+lines+"\r\nGET /smuggled HTTP/1.1\r\nHost: a.test\r\n\r\n", time.Second)
		check("an upgrade to "+name+" is refused", errors.Join(err, wants("statuses", "[400] true", fmt.Sprint(s, closed))))
	}
	check("none of them reached the app", errors.Join(wants("requests", before, w.app.count("/ws")), w.unsmuggled()))
}

func leaf(r reach, host string) (string, error) {
	c, err := r.tls(host, "http/1.1")
	if err != nil {
		return "", err
	}
	defer c.Close()
	return c.ConnectionState().PeerCertificates[0].SerialNumber.String(), nil
}

// changes: routes and certificates that change while connections are open.
func (w *world) changes() {
	c, in, s, err := w.in.socket("a.test", "/ws")
	check("a WebSocket is open before the changes", errors.Join(err, wants("status", 101, s)))
	h1 := w.in.browser(false)
	check("a request on a kept connection, before", status(h1, "https://a.test/", 200))
	apps := backend{w.good[0], "fd00:a::1"}

	w.both(w.route("flip.w.test", "Public", "*.w.test", apps))
	check("a route is added", eventually(func() error { return status(h1, "https://flip.w.test/", 200) }))
	before, err1 := leaf(w.in, "b.test")
	old := w.certs["b.test"]
	w.certs["b.test"] = w.ca.issue(old.ID, false, "b.test")
	w.both(with("Certificate", old.ID, w.certs["b.test"]))
	check("a certificate is replaced", errors.Join(err1, eventually(func() error {
		now, err := leaf(w.in, "b.test")
		if err == nil && now == before {
			err = errors.New("the old one is served")
		}
		return err
	})))
	flip := w.routes["flip.w.test"]
	w.both(with("Route", flip.ID, nil))
	check("a route is removed: 404 on the open connection", eventually(func() error { return status(h1, "https://flip.w.test/", 404) }))
	_, err = w.in.tls("flip.w.test")
	check("and no handshake for its name", unless(err))
	check("the WebSocket is still open", echoes(c, in, 1000))

	bad := w.certs["b.test"]
	bad.Key = w.certs["a.test"].Key
	now, _ := leaf(w.in, "b.test")
	w.both(with("Certificate", bad.ID, bad))
	time.Sleep(200 * time.Millisecond)
	still, err := leaf(w.in, "b.test")
	check("a certificate with another's key is not taken, and the one before stays", errors.Join(err, wants("serial", now, still)))
	w.both(with("Certificate", bad.ID, w.certs["b.test"]))

	w.both(w.route("a.test", "SignedIn", "a.test", apps))
	d, err := closes(c, in, 5*time.Second)
	if err == nil && d > 500*time.Millisecond {
		err = fmt.Errorf("after %v", d)
	}
	check("a route narrowed to people signed in ends a stranger's WebSocket", err)
	w.both(w.route("a.test", "Public", "a.test", apps, backend{w.good[1], "fd00:a::2"}))
	check("and is opened again", eventually(func() error { return status(h1, "https://a.test/", 200) }))

	w.both(w.route("flip.w.test", "SignedIn", "*.w.test", apps))
	twin := w.routes["flip.w.test"]
	twin.ID, twin.Who = newID(), "Public"
	w.both(with("Route", twin.ID, twin))
	time.Sleep(100 * time.Millisecond)
	_, err = w.in.tls("flip.w.test")
	check("of two routes at one name neither is served", unless(err))
	w.both(with("Route", twin.ID, nil))

	w.both(w.route("flip.w.test", "Public", "*.w.test", apps))
	eventually(func() error { return status(h1, "https://flip.w.test/", 200) })
	c, in, s, err = w.in.socket("flip.w.test", "/ws")
	check("a WebSocket on a route to be removed", errors.Join(err, wants("status", 101, s)))
	w.both(with("Route", w.routes["flip.w.test"].ID, nil))
	d, err = closes(c, in, 5*time.Second)
	if err == nil && d > 500*time.Millisecond {
		err = fmt.Errorf("after %v", d)
	}
	check("a removed route ends its WebSockets", err)
}

func eventually(f func() error) error {
	var err error
	for range 100 {
		if err = f(); err == nil {
			return nil
		}
		time.Sleep(20 * time.Millisecond)
	}
	return err
}

// oneReading: requests that two programs could read in two ways, and those out of bounds.
func (w *world) oneReading() {
	const smuggled = "GET /smuggled HTTP/1.1\r\nHost: a.test\r\n\r\n"
	head := "POST /echo HTTP/1.1\r\nHost: a.test\r\n"
	for _, c := range []struct {
		name, bytes string
		want        int
	}{
		{"two Host lines", "GET / HTTP/1.1\r\nHost: a.test\r\nHost: b.test\r\n\r\n", 400},
		{"two equal Host lines", "GET / HTTP/1.1\r\nHost: a.test\r\nHost: a.test\r\n\r\n", 400},
		{"no Host", "GET / HTTP/1.1\r\n\r\n", 400},
		{"a length and chunks", head + "Content-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 400},
		{"chunks and a length", head + "Transfer-Encoding: chunked\r\nContent-Length: 6\r\n\r\n0\r\n\r\n", 400},
		{"two lengths that differ", head + "Content-Length: 0\r\nContent-Length: 40\r\n\r\n", 400},
		{"two lengths in one line", head + "Content-Length: 0, 40\r\n\r\n", 400},
		{"a length with a sign", head + "Content-Length: +0\r\n\r\n", 400},
		{"a space before the colon", head + "Transfer-Encoding : chunked\r\n\r\n0\r\n\r\n", 400},
		{"a tab before the colon", head + "Transfer-Encoding\t: chunked\r\n\r\n0\r\n\r\n", 400},
		{"chunks not last", head + "Transfer-Encoding: chunked, identity\r\n\r\n0\r\n\r\n", 501},
		{"another coding", head + "Transfer-Encoding: xchunked\r\n\r\n0\r\n\r\n", 501},
		{"two codings", head + "Transfer-Encoding: chunked\r\nTransfer-Encoding: identity\r\n\r\n0\r\n\r\n", 400},
		{"a header by another spelling", head + "Transfer_Encoding: chunked\r\nContent-Length: 0\r\n\r\n", 400},
		{"a length by another spelling", head + "Content_Length: 40\r\nContent-Length: 0\r\n\r\n", 400},
		{"a line that goes on", head + "X: 1\r\n Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n", 400},
		{"a lone line feed", "GET / HTTP/1.1\nHost: a.test\n\n", 400},
		{"a lone carriage return", head + "X: 1\rTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n", 400},
		{"a zero byte", head + "X: 1\x00\r\nContent-Length: 0\r\n\r\n", 400},
		{"a whole address", "GET http://a.test/ HTTP/1.1\r\nHost: a.test\r\n\r\n", 400},
		{"a whole address of another host", "GET https://b.test/ HTTP/1.1\r\nHost: a.test\r\n\r\n", 400},
		{"a path with no slash", "GET @b.test/ HTTP/1.1\r\nHost: a.test\r\n\r\n", 400},
		{"CONNECT", "CONNECT a.test:443 HTTP/1.1\r\nHost: a.test\r\n\r\n", 400},
		{"TRACE", "TRACE / HTTP/1.1\r\nHost: a.test\r\nContent-Length: 0\r\n\r\n", 405},
		{"HTTP/1.0", "GET / HTTP/1.0\r\nHost: a.test\r\n\r\n", 505},
		{"no version", "GET /\r\n\r\n", 400},
		{"HTTP/2 without its handshake", "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", 505},
		{"101 headers", "GET / HTTP/1.1\r\nHost: a.test\r\n" + strings.Repeat("X: 1\r\n", 100) + "\r\n", 431},
		{"a header over 64 KiB", "GET / HTTP/1.1\r\nHost: a.test\r\nX: " + strings.Repeat("x", 70<<10) + "\r\n\r\n", 431},
		{"headers over 64 KiB in all", "GET / HTTP/1.1\r\nHost: a.test\r\n" + strings.Repeat("X: "+strings.Repeat("x", 1000)+"\r\n", 70) + "\r\n", 431},
		{"a path over 16 KiB", "GET /" + strings.Repeat("x", 17<<10) + " HTTP/1.1\r\nHost: a.test\r\n\r\n", 414},
		{"a body over 16 GiB", head + "Content-Length: 17179869185\r\n\r\n", 413},
	} {
		next := smuggled
		if c.want == 405 { // refused by its method, on a connection that is sound
			next = "GET / HTTP/1.1\r\nHost: a.test\r\nHost: a.test\r\n\r\n"
		}
		s, closed, err := w.in.say("a.test", c.bytes+next, 2*time.Second)
		if c.want == 405 && len(s) == 2 {
			s = s[:1]
		}
		check(fmt.Sprintf("%s: %d", c.name, c.want), errors.Join(err, wants("statuses", fmt.Sprintf("[%d] true", c.want), fmt.Sprint(s, closed))))
	}
	s, closed, err := w.in.say("a.test", "GET / HTTP/1.1\r\nHost: a.test\r\n\r\nGET / HTTP/1.1\r\nHost: a.test\r\nHost: b.test\r\n\r\n"+smuggled, time.Second)
	check("a refusal comes after the answers before it", errors.Join(err, wants("statuses", "[200 400] true", fmt.Sprint(s, closed))))
	s, _, err = w.in.say("a.test", "GET / HTTP/1.1\r\nHost: a.test\r\nX: "+strings.Repeat("x", 60<<10)+"\r\n\r\n", time.Second)
	check("a header of 60 KiB passes", errors.Join(err, wants("statuses", "[200]", s)))
	raw, err := w.in.tcp("80")
	if err == nil {
		s, closed, err = exchange(raw, "GET / HTTP/1.1\r\nHost: a.test\r\nHost: b.test\r\n\r\n"+smuggled, time.Second)
		raw.Close()
	}
	check("port 80 reads by the same rules", errors.Join(err, wants("statuses", "[400] true", fmt.Sprint(s, closed))))
	check("no smuggled request reached the app", w.unsmuggled())
}

// http2: what HTTP/2 can say that HTTP/1.1 could not.
func (w *world) http2() {
	many := make([]field, 101)
	for i := range many {
		many[i] = field{"x", "1"}
	}
	for _, c := range []struct {
		name, want string
		fields     []field
	}{
		{"a plain request", "200", get("a.test", "/")},
		{"another host than the TLS name", "421", get("b.test", "/")},
		{"a host line that differs", "400", get("a.test", "/", field{"host", "b.test"})},
		{"two host lines", "400", get("a.test", "/", field{"host", "a.test"}, field{"host", "a.test"})},
		{"101 headers", "431", get("a.test", "/", many...)},
		{"headers over 64 KiB", "431", get("a.test", "/", field{"x", strings.Repeat("x", 70<<10)})},
		{"a path over 16 KiB", "414", get("a.test", "/"+strings.Repeat("x", 17<<10))},
		{"a header by another spelling", "400", get("a.test", "/", field{"transfer_encoding", "chunked"})},
		{"CONNECT", "405 reset", []field{{":method", "CONNECT"}, {":authority", "a.test"}}},
		{"a WebSocket", "reset gone", []field{{":method", "CONNECT"}, {":protocol", "websocket"}, {":scheme", "https"}, {":authority", "a.test"}, {":path", "/ws"}}},
		{"a coding", "reset gone 400", get("a.test", "/", field{"transfer-encoding", "chunked"})},
		{"a line end in a value", "reset gone 400", get("a.test", "/", field{"x", "1\r\ntransfer-encoding: chunked"})},
		{"a name in capitals", "reset gone 400", get("a.test", "/", field{"X-Up", "1"})},
		{"a path with no slash", "reset gone 400", get("a.test", "smuggled")},
		{"a path with a space", "reset gone 400", get("a.test", "/ HTTP/1.1\r\nHost: b.test")},
	} {
		conn, err := w.in.h2("a.test")
		if err == nil {
			conn.ask(1, c.fields...)
			if a := conn.answer(); !slices.Contains(strings.Fields(c.want), a) {
				err = fmt.Errorf("want %s, got %s", c.want, a)
			}
			conn.Close()
		}
		check("HTTP/2: "+c.name+": "+strings.ReplaceAll(c.want, " ", " or "), err)
	}
	conn, err := w.in.h2("a.test")
	if err == nil {
		for i := range uint32(20_000) {
			if err := conn.ask(2*i+1, get("a.test", "/slow?ms=1000")...); err != nil {
				break
			}
			if _, err := conn.Write(h2frame(3, 0, 2*i+1, []byte{0, 0, 0, 8})); err != nil {
				break
			}
		}
		_, err = closes(conn, conn.in, 10*time.Second)
		conn.Close()
	}
	check("HTTP/2: 20,000 requests each taken back at once end the connection", err)
	check("and nothing else", errors.Join(status(w.in.browser(true), "https://a.test/", 200), w.edge1.alive(), w.unsmuggled()))
}

// trusted: the sender's own word on who it is and where from.
func (w *world) trusted() {
	names := strings.Fields(`X-Nextgen-User x-nextgen-user X_Nextgen_User X.Nextgen.User X-Nextgen_Subject X-NEXTGEN-ISSUER X-Nextgen-Groups X-Nextgen-Anything
		X-Forwarded-User X_Forwarded_User X-Forwarded-For X_Forwarded_For X-Forwarded-Host X-Forwarded-Proto X-Forwarded-Email X-Forwarded-Groups X-Forwarded-Preferred-Username X-Forwarded-Port X-Forwarded-Prefix X-Forwarded-Client-Cert
		Forwarded X-Real-IP X_Real_IP True-Client-IP CF-Connecting-IP X-Client-IP
		Remote-User Remote_User REMOTE-USER Remote-Groups Remote-Name Remote-Email X-Remote-User X-Remote-Group
		X-Auth-Request-User X-Auth-Request-Email X-Auth-User X-WebAuth-User X_WebAuth_User X-Authentik-Username X-Authentik-Groups
		Cf-Access-Authenticated-User-Email Cf-Access-Jwt-Assertion Tailscale-User-Login X-Goog-Authenticated-User-Email X-MS-Client-Principal X-MS-Client-Principal-Name X-Amzn-Oidc-Identity X-Pomerium-Jwt-Assertion X-Vouch-User
		SSL-Client-Verify X-SSL-Client-CN X-Client-Cert X-Original-URL X-Rewrite-URL Proxy-Authorization`)
	raw := "GET /headers?q HTTP/1.1\r\nHost: a.test\r\nConnection: X-Hop\r\nX-Hop: evil\r\nKeep-Alive: evil\r\nTE: trailers\r\nX-Mine: kept\r\n"
	var fields []field
	for _, n := range names {
		raw += n + ": evil\r\n"
		fields = append(fields, field{strings.ToLower(n), "evil"})
	}
	seen := func(body string) error {
		var h http.Header
		if err := json.Unmarshal([]byte(body), &h); err != nil {
			return err
		}
		var let []string
		for name, values := range h {
			if slices.Contains(values, "evil") {
				let = append(let, name)
			}
		}
		slices.Sort(let)
		if len(let) > 0 {
			return fmt.Errorf("the app saw %d of the sender's: %v", len(let), let)
		}
		return errors.Join(wants("X-Mine", "[kept]", h["X-Mine"]), wants("X-Forwarded-For", "[127.0.0.9]", h["X-Forwarded-For"]), wants("X-Forwarded-Proto", "[https]", h["X-Forwarded-Proto"]),
			wants("X-Forwarded-Host", "[a.test]", h["X-Forwarded-Host"]), wants("Host", "[a.test]", h["Host"]))
	}
	from := w.in.by("127.0.0.9")
	c, err := from.tls("a.test", "http/1.1")
	if err == nil {
		io.WriteString(c, raw+"\r\n")
		var resp *http.Response
		if resp, err = http.ReadResponse(bufio.NewReader(c), nil); err == nil {
			b, _ := io.ReadAll(resp.Body)
			err = seen(string(b))
		}
		c.Close()
	}
	check(fmt.Sprintf("none of %d headers that say who the sender is reaches the app", len(names)), err)
	conn, err := from.h2("a.test")
	if err == nil {
		conn.ask(1, get("a.test", "/headers", append(fields, field{"x-mine", "kept"})...)...)
		var body []byte
		for err == nil {
			var kind, flags byte
			var p []byte
			if kind, flags, _, p, err = conn.frame(5 * time.Second); kind == 0 {
				if body = append(body, p...); flags&1 == 1 {
					break
				}
			}
		}
		if err == nil {
			err = seen(string(body))
		}
		conn.Close()
	}
	check("nor over HTTP/2", err)

	g, err := fetch(w.in.browser(false), "GET", "https://a.test/cookies", nil, "Cookie", "a=1; __Host-nextgen-sign-in=evil; b=2", "Cookie", "__HOST-Nextgen-x=evil")
	check("cookies of the gateway's go neither way", errors.Join(err, wants("the app got", `["a=1; b=2"]`, g.body), wants("the client got", "[mine=1]", g.header["Set-Cookie"])))
}

// shares: what one sender, one route or one slow side may take from the others.
func (w *world) shares() {
	hold := func(r reach, host string, n int) (held []net.Conn, refused int) {
		for range n {
			c, err := r.tls(host, "http/1.1")
			if err != nil {
				refused++
				continue
			}
			held = append(held, c)
		}
		return
	}
	drop := func(held []net.Conn) {
		for _, c := range held {
			c.Close()
		}
	}
	held, refused := hold(w.in.by("127.0.1.1"), "a.test", 260)
	check("250 connections from one address, and no more", wants("held, refused", "250 10", fmt.Sprint(len(held), " ", refused)))
	check("another address is served meanwhile", status(w.in.by("127.0.1.2").browser(false), "https://a.test/", 200))
	drop(held)
	check("its share is given back", eventually(func() error { return status(w.in.by("127.0.1.1").browser(false), "https://a.test/", 200) }))
	held, refused = nil, 0
	for i := range 52 {
		h, n := hold(w.six.by(fmt.Sprintf("2001:db8:5:5::%x", i+1)), "six.test", 5)
		held, refused = append(held, h...), refused+n
	}
	check("250 from one IPv6 /64, whatever the address", wants("held, refused", "250 10", fmt.Sprint(len(held), " ", refused)))
	check("another /64 is served meanwhile", status(w.six.by("2001:db8:5:6::1").browser(false), "https://six.test/", 200))
	drop(held)

	// One slow application, asked by six addresses at once, over HTTP/2 to spare connections.
	var wg sync.WaitGroup
	var ok, full, share, other atomic.Int64
	for i := range 6 {
		c := w.in.by(fmt.Sprintf("127.0.2.%d", i+1)).browser(true)
		status(c, "https://slow.w.test/", 200)
		for range 240 {
			wg.Go(func() {
				g, err := fetch(c, "GET", "https://slow.w.test/slow?ms=4000", nil)
				switch {
				case err == nil && g.status == 200:
					ok.Add(1)
				case err == nil && g.status == 503:
					full.Add(1)
				case err == nil && g.status == 429:
					share.Add(1)
				default:
					other.Add(1)
				}
			})
		}
	}
	err := eventually(func() error { return wants("requests at the slow app", 1000, w.slow.held.Load()) })
	check("one route holds 1,000 requests, and no more", err)
	slowest, err := time.Duration(0), error(nil)
	c := w.in.by("127.0.2.100").browser(false)
	for range 50 {
		from := time.Now()
		err = errors.Join(err, status(c, "https://a.test/", 200))
		slowest = max(slowest, time.Since(from))
	}
	if slowest > 500*time.Millisecond {
		err = errors.Join(err, fmt.Errorf("the slowest took %v", slowest))
	}
	check("another route is served meanwhile", err)
	wg.Wait()
	check("the rest got 503", wants("200, 503, 429, other", "1000 440 0 0", fmt.Sprint(ok.Load(), " ", full.Load(), " ", share.Load(), " ", other.Load())))
	note("the slowest of 50 requests to the other route: %v", slowest.Round(time.Millisecond/10))

	for _, h2 := range []bool{false, true} {
		w.app.flooded.Store(0)
		before := w.edge1.mib()
		b := w.in.browser(h2)
		resp, err := b.Get("https://a.test/flood")
		if err == nil {
			time.Sleep(1500 * time.Millisecond)
			sent := w.app.flooded.Load() >> 20
			grew := w.edge1.mib() - before
			if sent > 32 || grew > 16 {
				err = fmt.Errorf("the app had sent %d MiB and the gateway grew by %.1f MiB", sent, grew)
			}
			note("a client that reads nothing: the app got rid of %d MiB, the gateway grew by %.1f MiB", sent, grew)
			from := time.Now()
			n, _ := io.CopyN(io.Discard, resp.Body, 256<<20)
			note("and once it reads: %.0f MiB/s", float64(n>>20)/time.Since(from).Seconds())
			resp.Body.Close()
		}
		check(fmt.Sprintf("an app is read no faster than its client takes (HTTP/2: %v)", h2), err)
	}
	before := w.edge1.mib()
	var given atomic.Int64
	req, _ := http.NewRequest("POST", "https://a.test/undrunk", io.LimitReader(counted{&given}, 256<<20))
	done := make(chan error, 1)
	go func() {
		resp, err := w.in.browser(false).Do(req)
		if err == nil {
			err = wants("status", 200, resp.StatusCode)
			resp.Body.Close()
		}
		done <- err
	}()
	time.Sleep(1500 * time.Millisecond)
	err = nil
	if n, grew := given.Load()>>20, w.edge1.mib()-before; n > 32 || grew > 16 {
		err = fmt.Errorf("the client had sent %d MiB and the gateway grew by %.1f MiB", n, grew)
	}
	check("a client is read no faster than the app takes", err)
	close(w.app.release)
	check("and all of its 256 MiB arrive", errors.Join(<-done, wants("bytes", 256<<20, w.app.drunk.Load())))
}

type counted struct{ n *atomic.Int64 }

func (c counted) Read(b []byte) (int, error) { c.n.Add(int64(len(b))); return len(b), nil }

// late: all that takes its time, at once; meanwhile others are served.
func (w *world) late() {
	var wg sync.WaitGroup
	run := func(name string, least, most time.Duration, f func() error) {
		wg.Go(func() {
			from := time.Now()
			err := f()
			if d := time.Since(from); err == nil && (d < least || d > most) {
				err = fmt.Errorf("after %v", d)
			} else if err == nil {
				name += fmt.Sprintf(" (%.1f s)", d.Seconds())
			}
			check(name, err)
		})
	}
	s := time.Second
	run("a client that never shakes hands is let go", 9*s, 12*s, func() error {
		c, err := w.in.tcp("443")
		if err != nil {
			return err
		}
		defer c.Close()
		_, err = closes(c, c, 20*s)
		return err
	})
	run("a head that comes a byte at a time: 408", 9*s, 12*s, func() error {
		c, err := w.in.tls("a.test", "http/1.1")
		if err != nil {
			return err
		}
		defer c.Close()
		go func() {
			for _, b := range []byte("GET / HTTP/1.1\r\nHost: a.test\r\nX: " + strings.Repeat("x", 1000)) {
				if _, err := c.Write([]byte{b}); err != nil {
					return
				}
				time.Sleep(200 * time.Millisecond)
			}
		}()
		st, closed, err := exchange(c, "", 20*s)
		return errors.Join(err, wants("statuses", "[408] true", fmt.Sprint(st, closed)))
	})
	run("a body that stops: 408", 29*s, 33*s, func() error {
		st, closed, err := w.in.say("a.test", "POST /echo HTTP/1.1\r\nHost: a.test\r\nContent-Length: 100\r\n\r\nabc", 50*s)
		return errors.Join(err, wants("statuses", "[408] true", fmt.Sprint(st, closed)))
	})
	run("an app that does not answer: 504", 59*s, 63*s, func() error { return status(w.in.browser(true), "https://a.test/slow?ms=100000", 504) })
	run("a quiet HTTP/1.1 connection is closed", 74*s, 78*s, func() error {
		st, closed, err := w.in.say("a.test", "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n", 120*s)
		return errors.Join(err, wants("statuses", "[200] true", fmt.Sprint(st, closed)))
	})
	run("a quiet HTTP/2 connection is closed", 74*s, 105*s, func() error {
		c, err := w.in.h2("a.test")
		if err != nil {
			return err
		}
		defer c.Close()
		c.ask(1, get("a.test", "/")...)
		for {
			if _, _, _, _, err := c.frame(120 * s); err != nil {
				var late net.Error
				if errors.As(err, &late) && late.Timeout() {
					return errors.New("still open")
				}
				return nil
			}
		}
	})
	run("an HTTP/1.1 client that takes nothing is let go", 55*s, 70*s, func() error {
		c, err := w.in.tls("slow.w.test", "http/1.1")
		if err != nil {
			return err
		}
		defer c.Close()
		io.WriteString(c, "GET /flood HTTP/1.1\r\nHost: slow.w.test\r\n\r\n")
		return ended(w.slow.cut.Load, 70*s)
	})
	run("an HTTP/2 client that opens no window is told to go, then let go", 115*s, 130*s, func() error {
		c, err := w.in.h2("a.test", 4, 0)
		if err != nil {
			return err
		}
		defer c.Close()
		c.ask(1, get("a.test", "/length?n=1000000")...)
		told := false
		for end := time.Now().Add(140 * s); time.Now().Before(end); {
			kind, _, _, _, err := c.frame(100 * s)
			told = told || kind == 7
			if err != nil {
				return wants("told", true, told)
			}
		}
		return errors.New("still open")
	})
	stop := make(chan struct{})
	served := make(chan error, 1)
	go func() {
		c := w.in.by("127.0.3.1").browser(true)
		for n := 0; ; n++ {
			from := time.Now()
			err := status(c, "https://a.test/", 200)
			if d := time.Since(from); err == nil && d > s/2 {
				err = fmt.Errorf("request %d took %v", n, d)
			}
			if err != nil {
				served <- err
				return
			}
			select {
			case <-stop:
				served <- nil
				return
			case <-time.After(100 * time.Millisecond):
			}
		}
	}()
	wg.Wait()
	close(stop)
	check("another client was served all the while", <-served)
}

// ended waits for a count to be above nothing.
func ended(f func() int64, within time.Duration) error {
	for end := time.Now().Add(within); time.Now().Before(end); time.Sleep(50 * time.Millisecond) {
		if f() > 0 {
			return nil
		}
	}
	return errors.New("still there")
}

// refusedAtOnce: row s3's second half, from the agent's message to the first request refused.
func (w *world) refusedAtOnce() {
	r := w.routes["s3.w.test"]
	var worst, sum time.Duration
	var err error
	const rounds = 50
	for i := 0; i < rounds && err == nil; i++ {
		type one struct {
			from, to time.Time
			status   int
		}
		var mu sync.Mutex
		var all []one
		stop := make(chan struct{})
		var wg sync.WaitGroup
		for range 4 {
			c := w.in.browser(false)
			if err = eventually(func() error { return status(c, "https://s3.w.test/", 200) }); err != nil {
				break
			}
			wg.Go(func() {
				for {
					select {
					case <-stop:
						return
					default:
					}
					from := time.Now()
					g, err := fetch(c, "GET", "https://s3.w.test/", nil)
					if err != nil {
						g.status = -1
					}
					mu.Lock()
					all = append(all, one{from, time.Now(), g.status})
					mu.Unlock()
				}
			})
		}
		time.Sleep(20 * time.Millisecond)
		said := w.one.apply(with("Route", r.ID, nil))
		refused := func() bool {
			mu.Lock()
			defer mu.Unlock()
			return slices.ContainsFunc(all, func(o one) bool { return o.status == 404 })
		}
		for !refused() && time.Since(said) < 2*time.Second {
			time.Sleep(time.Millisecond)
		}
		time.Sleep(10 * time.Millisecond) // for one that is served after it
		close(stop)
		wg.Wait()
		first := time.Time{}
		for _, o := range all {
			if o.status == 404 && (first.IsZero() || o.to.Before(first)) {
				first = o.to
			}
		}
		if first.IsZero() {
			err = errors.New("no request was refused within 2 s")
			break
		}
		for _, o := range all {
			if o.status != 200 && o.status != 404 {
				err = fmt.Errorf("a request got %d", o.status)
			}
			if o.status == 200 && o.from.After(first) {
				err = errors.New("a request was served after the first refusal")
			}
		}
		took := first.Sub(said)
		worst, sum = max(worst, took), sum+took
		w.one.apply(with("Route", r.ID, r))
	}
	check("a removed route's next request is refused, and none after it is served", err)
	note("s3, the edge's part: from the agent's Act to the first refusal: mean %v, worst %v of %d (row s3 allows 20 ms from the commit)", (sum / rounds).Round(time.Microsecond), worst.Round(time.Microsecond), rounds)
	if err = nil; worst > 20*time.Millisecond {
		err = fmt.Errorf("the slowest took %v", worst)
	}
	budget("row s3 holds", err)
}

// underLoad: a hundred changes a second while clients ask.
func (w *world) underLoad() {
	var asked, bad atomic.Int64
	var first atomic.Pointer[string]
	stop := make(chan struct{})
	var wg sync.WaitGroup
	loop := func(f func() error) {
		wg.Go(func() {
			for {
				select {
				case <-stop:
					return
				default:
				}
				asked.Add(1)
				if err := f(); err != nil {
					bad.Add(1)
					s := err.Error()
					first.CompareAndSwap(nil, &s)
				}
			}
		})
	}
	for i := range 8 {
		c := w.in.by(fmt.Sprintf("127.0.4.%d", i+1)).browser(i%2 == 0)
		loop(func() error { return status(c, "https://a.test/", 200) })
		loop(func() error {
			g, err := fetch(c, "POST", "https://a.test/echo", strings.NewReader("hello"))
			return errors.Join(err, wants("answer", "5 <nil> map[]", g.body))
		})
	}
	var fresh atomic.Int64
	for i := range 2 {
		r := w.in.by(fmt.Sprintf("127.0.5.%d", i+1))
		loop(func() error { // a new connection each time, to the name whose certificate changes
			fresh.Add(1)
			s, _, err := r.say("b.test", "GET / HTTP/1.1\r\nHost: b.test\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 5*time.Second)
			return errors.Join(err, wants("statuses", "[200]", s))
		})
	}
	id := w.certs["b.test"].ID
	certs := []certificate{w.ca.issue(id, false, "b.test"), w.ca.issue(id, false, "b.test")}
	i1, i2 := backend{w.good[0], "fd00:a::1"}, backend{w.good[1], "fd00:a::2"}
	tick := time.NewTicker(10 * time.Millisecond)
	const changes = 1000
	for i := range changes {
		<-tick.C
		cs := []change{with("Certificate", id, certs[i%2]), w.route("a.test", "Public", "a.test", [][]backend{{i1}, {i2}, {i2, i1}}[i%3]...)}
		if r := w.route("flip.w.test", "Public", "*.w.test", i1); i%2 == 0 {
			cs = append(cs, r)
		} else {
			cs = append(cs, with(r.k.kind, r.k.id, nil))
		}
		w.one.apply(cs...)
	}
	tick.Stop()
	close(stop)
	wg.Wait()
	var err error
	if n := bad.Load(); n > 0 {
		err = fmt.Errorf("%d of %d failed, the first: %s", n, asked.Load(), *first.Load())
	}
	check("no request fails while a route, another's instances and a certificate change 100 times a second", err)
	note("%d requests in 10 s, %d of them on a new connection, through %d changes; %d connections to the app", asked.Load(), fresh.Load(), changes, w.app.conns.Load())
}

// agentGone: the agent goes and comes back, as in a release.
func (w *world) agentGone() {
	c, in, s, err := w.in.socket("a.test", "/ws")
	check("a WebSocket is open before the agent goes", errors.Join(err, wants("status", 101, s)))
	h := w.in.browser(true)
	w.one.hangUp(false)
	err = nil
	for range 20 {
		err = errors.Join(err, status(h, "https://a.test/", 200))
		time.Sleep(20 * time.Millisecond)
	}
	check("the edge serves on without its agent", err)
	check("the agent comes back with no sockets, and the edge serves on those it has", w.one.serving())
	check("nothing was closed", errors.Join(echoes(c, in, 100), status(h, "https://a.test/", 200)))
	c.Close()
	r := w.routes["x.w.test"]
	w.one.mu.Lock()
	delete(w.one.items, key{"Route", r.ID})
	w.one.order = slices.DeleteFunc(w.one.order, func(k key) bool { return k.id == r.ID })
	w.one.mu.Unlock()
	w.one.hangUp(true)
	check("what the agent no longer says when it is back is gone", errors.Join(w.one.serving(), unless(status(h, "https://x.w.test/", 200))))
	w.one.apply(with("Route", r.ID, r))
}

// stops: SIGTERM, and a kill.
func (w *world) stops() {
	done := make(chan error, 1)
	go func() { done <- status(w.in.browser(false), "https://a.test/slow?ms=1500", 200) }()
	c, in, _, err := w.in.socket("a.test", "/ws")
	time.Sleep(300 * time.Millisecond)
	ended := make(chan time.Duration, 1)
	go func() { ended <- w.edge1.stop(syscall.SIGTERM) }()
	d, err2 := closes(c, in, 3*time.Second)
	if err2 == nil && d > time.Second {
		err2 = fmt.Errorf("after %v", d)
	}
	check("a stop ends WebSockets at once", errors.Join(err, err2))
	// This one waits in the socket, which the agent holds, for the next edge.
	waits := make(chan error, 1)
	go func() { waits <- status(w.in.browser(false), "https://a.test/", 200) }()
	check("and lets a request that runs finish", <-done)
	took := <-ended
	check("then it exits", wants("code", 0, w.edge1.cmd.ProcessState.ExitCode()))
	note("it exited %v after SIGTERM", took.Round(time.Millisecond))
	w.one.hangUp(true)
	w.edge1, err = start(w.one.path)
	check("a new connection waits for the next edge", errors.Join(err, <-waits))
	w.edge1.stop(syscall.SIGKILL)
	w.one.hangUp(true)
	w.edge1, err = start(w.one.path)
	check("a killed edge is replaced", errors.Join(err, status(w.in.browser(true), "https://a.test/", 200)))
}

// memory: row m5.
func (w *world) memory() {
	w.edge1.stop(syscall.SIGTERM)
	w.one.hangUp(true)
	var err error
	if w.edge1, err = start(w.one.path); err != nil {
		check("m5", err)
		return
	}
	err = w.one.serving()
	time.Sleep(3 * time.Second)
	idle := w.edge1.mib()
	const total = 10_000
	conns := make([]net.Conn, total)
	var wg sync.WaitGroup
	var bad atomic.Int64
	next := make(chan int)
	for range 100 {
		wg.Go(func() {
			for i := range next {
				c, err := w.in.by(fmt.Sprintf("127.1.%d.1", i/200)).tls("a.test", "http/1.1")
				if err != nil {
					bad.Add(1)
					continue
				}
				io.WriteString(c, "GET / HTTP/1.1\r\nHost: a.test\r\n\r\n")
				c.SetReadDeadline(time.Now().Add(10 * time.Second))
				if n, _ := c.Read(make([]byte, 512)); n < 12 {
					bad.Add(1)
				}
				conns[i] = c
			}
		})
	}
	for i := range total {
		next <- i
	}
	close(next)
	wg.Wait()
	time.Sleep(3 * time.Second)
	open := w.edge1.mib()
	for _, c := range conns {
		if c != nil {
			c.Close()
		}
	}
	time.Sleep(60 * time.Second)
	after := w.edge1.mib()
	each := (open - idle) * 1024 / total
	note("m5: idle %.1f MiB (10); each of %d open connections %.1f KiB (32), %.0f MiB in all; 60 s after they closed %.1f MiB (60)", idle, total, each, open, after)
	if n := bad.Load(); n > 0 {
		err = errors.Join(err, fmt.Errorf("%d of %d connections failed", n, total))
	}
	check("10,000 connections are held at once, each with an answer", err)
	if err = nil; idle > 10 || each > 32 || after > 60 {
		err = errors.New("over the budget")
	}
	budget("row m5 holds", err)
}
