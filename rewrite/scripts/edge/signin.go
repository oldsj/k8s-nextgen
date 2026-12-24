package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

var shown = regexp.MustCompile(`<strong id="code">([A-Z2-9]{8})</strong>`)

const html, page = "text/html", "Accept"

// open loads a page as a browser does and follows where it is sent, for at most ten steps. It
// returns the last answer, its address and every cookie line on the way.
func open(c *http.Client, address string) (got, string, []string, error) {
	var set []string
	for range 10 {
		g, err := fetch(c, "GET", address, nil, page, html)
		if err != nil {
			return g, address, set, err
		}
		set = append(set, g.header["Set-Cookie"]...)
		to := g.header.Get("Location")
		if to == "" {
			return g, address, set, nil
		}
		address = to
	}
	return got{}, address, set, errors.New("sent on for ever")
}

func code(g got) string {
	if m := shown.FindStringSubmatch(g.body); m != nil {
		return m[1]
	}
	return ""
}

// admit does what `nextgen sign-in admit` leads to.
func (w *world) admit(code string, lasts, opens time.Duration) liveSignIn {
	l := liveSignIn{ID: newID(), Person: person, Name: "Zoë <x>", Groups: []string{}, EndsMs: time.Now().Add(lasts).UnixMilli(),
		Code: admitted{hex.EncodeToString([]byte(code)), time.Now().Add(opens).UnixMilli()}}
	w.both(with("LiveSignIn", l.ID, l))
	time.Sleep(100 * time.Millisecond)
	return l
}

func (w *world) signIn() {
	const wanted = "https://p.test/headers?a=//evil.test/&b=1"
	h1 := w.in.browser(false)
	check("a request that is no page load: 401 and no redirect", errors.Join(status(h1, wanted, 401), status(h1, wanted, 401, page, html, "Sec-Fetch-Mode", "cors")))
	g, err := fetch(h1, "POST", wanted, strings.NewReader("x"), page, html)
	check("nor is a POST sent away", errors.Join(err, wants("status", 401, g.status)))
	_, _, s, err := w.in.socket("p.test", "/ws")
	check("a WebSocket with no sign-in: 401", errors.Join(err, wants("status", 401, s)))

	alice, mallory := w.in.browser(true), w.in.browser(false)
	g, at, set, err := open(alice, wanted)
	first := code(g)
	check("a page load is sent to the code page", errors.Join(err, wants("status", 200, g.status), wants("host", true, strings.HasPrefix(at, "https://in.test/.nextgen/sign-in/code?state=") && first != "")))
	again, _, _, err := open(alice, at)
	check("the page keeps its code when it loads again", errors.Join(err, wants("code", first, code(again))))
	theirs, _, _, err := open(mallory, at)
	check("another browser at the same address is shown another", errors.Join(err, wants("another", true, code(theirs) != "" && code(theirs) != first)))
	check("the code is in the page alone", wants("found elsewhere", false, strings.Contains(at+strings.Join(set, "")+fmt.Sprint(g.header), first)))

	// Someone who copied the browser's own cookie before the code was admitted.
	thief := w.in.browser(true)
	in, _ := url.Parse("https://in.test/")
	thief.Jar.SetCookies(in, alice.Jar.Cookies(in))
	check("a wrong code opens nothing", func() error {
		l := w.admit("ZZZZZZZZ", time.Hour, time.Minute)
		defer w.both(with("LiveSignIn", l.ID, nil))
		g, _, _, err := open(alice, at)
		return errors.Join(err, wants("code", first, code(g)))
	}())
	check("a code admitted too long ago opens nothing", func() error {
		l := w.admit(first, time.Hour, -time.Second)
		defer w.both(with("LiveSignIn", l.ID, nil))
		g, _, _, err := open(alice, at)
		return errors.Join(err, wants("code", first, code(g)))
	}())

	w.admit(first, 12*time.Hour, 5*time.Minute)
	g, to, set, err := open(alice, at)
	check("once admitted, the browser is at the page it wanted", errors.Join(err, wants("address", wanted, to), wants("status", 200, g.status)))
	var h http.Header
	json.Unmarshal([]byte(g.body), &h)
	check("and the app is told who it is", errors.Join(wants("user", "[Zoë <x>]", h["X-Nextgen-User"]), wants("subject", "["+person+"]", h["X-Nextgen-Subject"]),
		wants("issuer", "[https://in.test]", h["X-Nextgen-Issuer"]), wants("cookies", "[]", h["Cookie"])))
	err = nil
	for _, line := range set {
		if !strings.HasPrefix(line, "__Host-nextgen-") || !strings.Contains(line, "; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=") || strings.Contains(line, "Domain") {
			err = errors.Join(err, fmt.Errorf("%.200s", line))
		}
	}
	check(fmt.Sprintf("each of the %d cookies is of one host, Secure, HttpOnly and SameSite", len(set)), err)
	g, _, _, err = open(thief, at)
	check("a code is used once: a copy of the browser's cookie opens nothing after it", errors.Join(err, wants("a code page", true, code(g) != "")))
	g, _, _, err = open(alice, "https://q.test/headers")
	check("the next route needs no code", errors.Join(err, wants("status", 200, g.status)))
	g, _, _, err = open(alice, "https://m.test/headers")
	check("a route for this person lets them in", errors.Join(err, wants("status", 200, g.status)))
	g, _, _, err = open(alice, "https://n.test/headers")
	check("one for others does not", errors.Join(err, wants("status", 403, g.status)))
	// A code is nobody's word on groups, and here is no provider to ask.
	g, at, _, err = open(alice, "https://g.test/headers")
	check("nor one for groups, for which a provider is wanted", errors.Join(err, wants("status", 503, g.status), wants("at the sign-in host", true, strings.HasPrefix(at, "https://in.test/"))))

	p, _ := url.Parse("https://p.test/")
	mine := ""
	for _, c := range alice.Jar.Cookies(p) {
		if c.Name == "__Host-nextgen-sign-in" {
			mine = c.Value
		}
	}
	try := func(r reach, host, value string) int {
		g, err := fetch(r.browser(false), "GET", "https://"+host+"/headers", nil, "Cookie", "__Host-nextgen-sign-in="+value)
		if err != nil {
			return -1
		}
		return g.status
	}
	parts := strings.Split(mine, ".")
	later := strings.Join([]string{parts[0], "99999999999", parts[2], parts[3]}, ".")
	check("its cookie is good at its own host and no other", wants("statuses", "200 401", fmt.Sprint(try(w.in, "p.test", mine), " ", try(w.in, "q.test", mine))))
	// One digit of its signature made another, the first and the last.
	other := func(at int) string {
		digit := "0"
		if mine[at] == '0' {
			digit = "1"
		}
		return mine[:at] + digit + mine[at+1:]
	}
	macStart, macEnd := len(mine)-len(parts[3]), len(mine)-1
	check("and not when it is changed", wants("statuses", "401 401 401 401", fmt.Sprint(try(w.in, "p.test", later), " ", try(w.in, "p.test", other(macStart)), " ", try(w.in, "p.test", other(macEnd)), " ", try(w.in, "p.test", "1.2.3.4"))))
	check("the other edge of this gateway takes it", wants("status", 200, try(w.in2, "p.test", mine)))

	w.crossOrigin("__Host-nextgen-sign-in=" + mine)

	// Mallory begins a sign-in, has it admitted, and sends Alice the last address of it.
	victim := w.in.browser(true)
	_, _, _, err = open(victim, "https://p.test/")
	g, at, _, err2 := open(mallory, "https://p.test/")
	lm := w.admit(code(g), time.Hour, time.Minute)
	handed, err3 := fetch(mallory, "GET", at, nil, page, html)
	last := handed.header.Get("Location")
	g, err4 := fetch(victim, "GET", last, nil, page, html)
	check("a sign-in begun in one browser cannot be put in another", errors.Join(err, err2, err3, err4, wants("the address", true, strings.HasPrefix(last, "https://p.test/.nextgen/sign-in/done?ticket=")),
		wants("status", 400, g.status), wants("cookies", "[]", g.header["Set-Cookie"])))
	w.both(with("LiveSignIn", lm.ID, nil))
	for _, c := range []struct{ what, address string }{
		{"a changed state", "https://in.test/.nextgen/sign-in/code?state=2.99999999999.00.00"},
		{"no state", "https://in.test/.nextgen/sign-in/code"},
		{"two states", at + "&state=x"},
		{"a ticket of another route", strings.Replace(last, "p.test", "q.test", 1)},
	} {
		check(c.what+": 400", status(w.in.browser(false), c.address, 400, page, html))
	}
	check("the sign-in host serves nothing else", errors.Join(status(h1, "https://in.test/", 404), status(h1, "https://in.test/headers", 404)))

	for _, path := range []string{"//evil.test/x", "/\\evil.test", "/.nextgen/other", "/" + strings.Repeat("x", 5000)} {
		b := w.in.browser(false)
		c, err := w.in.tls("p.test", "http/1.1")
		if err == nil {
			c.Close()
		}
		req := &http.Request{Method: "GET", URL: &url.URL{Scheme: "https", Host: "p.test", Opaque: path}, Header: http.Header{page: {html}}}
		if strings.HasPrefix(path, "//") {
			req.URL.Opaque = "" // Go would write this one as a host
			req.URL.Path = path
		}
		resp, err := b.Do(req)
		where := ""
		if err == nil {
			resp.Body.Close()
			var g got
			if resp.StatusCode == 302 {
				var at string
				g, at, _, err = open(b, resp.Header.Get("Location"))
				lx := w.admit(code(g), time.Hour, time.Minute)
				for range 3 {
					g, err = fetch(b, "GET", at, nil, page, html)
					if at = g.header.Get("Location"); strings.Contains(at, "ticket=") {
						continue
					}
					break
				}
				where = at
				w.both(with("LiveSignIn", lx.ID, nil))
			} else {
				where = fmt.Sprint(resp.StatusCode)
			}
		}
		u, _ := url.Parse(where)
		if err == nil && where != "404" && (u == nil || u.Host != "p.test") {
			err = fmt.Errorf("sent to %q", where)
		}
		check(fmt.Sprintf("the way back stays at its host: %.20q", path), err)
	}

	// Sign-out, with a WebSocket and a stream open at the other edge.
	ws, wsIn, s, err := w.in2.socket("p.test", "/ws", "Cookie", "__Host-nextgen-sign-in="+mine)
	check("a WebSocket is open at the other edge", errors.Join(err, wants("status", 101, s)))
	check("another site cannot sign a person out", errors.Join(status(alice, "https://p.test/.nextgen/sign-out", 403, "Sec-Fetch-Site", "cross-site"),
		status(alice, "https://p.test/.nextgen/sign-out", 403, "Origin", "https://q.test"), wants("still in", 200, try(w.in, "p.test", mine))))
	g, err = fetch(alice, "POST", "https://p.test/.nextgen/sign-out", nil, "Sec-Fetch-Site", "same-origin")
	check("sign-out ends the sign-in here at once", errors.Join(err, wants("status", 200, g.status), wants("p.test", 401, try(w.in, "p.test", mine))))
	d, err := closes(ws, wsIn, 5*time.Second)
	if err == nil && d > time.Second {
		err = fmt.Errorf("after %v", d)
	}
	check("and at the other edge, with the WebSocket open there", errors.Join(err, wants("the other", 401, try(w.in2, "p.test", mine))))
	check("the edge says so until the set holds it no more", w.one.until(func(f fromEdge) bool { return len(f.SignedOut) == 0 }))
	g, _, _, err = open(alice, "https://q.test/headers")
	check("the browser is shown a new code", errors.Join(err, wants("a code page", true, code(g) != "" && code(g) != first)))

	// An end by the clock.
	g, at, _, _ = open(alice, "https://p.test/headers")
	w.admit(code(g), 3*time.Second, time.Minute)
	g, _, set, err = open(alice, at)
	mine = ""
	for _, line := range set {
		if v, ok := strings.CutPrefix(line, "__Host-nextgen-sign-in="); ok {
			mine, _, _ = strings.Cut(v, ";")
		}
	}
	ws, wsIn, s, err2 = w.in.socket("p.test", "/ws", "Cookie", "__Host-nextgen-sign-in="+mine)
	check("a sign-in of 3 s lets in", errors.Join(err, err2, wants("status", "200 101", fmt.Sprint(g.status, s))))
	if err2 == nil && s == 101 {
		_, err = closes(ws, wsIn, 5*time.Second)
		check("and ends by itself, with its WebSocket", errors.Join(err, wants("status", 401, try(w.in, "p.test", mine))))
	}

	flood := w.in.by("127.0.9.9").browser(true)
	var many, fine int
	for range 100 {
		g, err := fetch(flood, "GET", at, nil, page, html)
		if err == nil && g.status == 429 {
			many++
		} else if err == nil && g.status == 200 {
			fine++
		}
	}
	err = nil
	if fine < 30 || fine > 40 || many != 100-fine {
		err = fmt.Errorf("%d served, %d refused", fine, many)
	}
	check("a hundred loads of the code page from one address: about 30 served, the rest 429", err)
	g, _, _, err = open(w.in.by("127.0.9.10").browser(true), "https://p.test/")
	check("another address still gets a code", errors.Join(err, wants("a code page", true, code(g) != "")))
}

// crossOrigin: what a page on another host can have a signed-in person's browser send. The cookie
// comes with it from any host under the same domain, so only these headers tell.
func (w *world) crossOrigin(cookie string) {
	const own, neighbor, site = "https://p.test", "https://q.test", "Sec-Fetch-Site"
	cases := []struct {
		name    string
		headers []string
		passes  bool
	}{
		{"its own page", []string{"Origin", own, site, "same-origin"}, true},
		{"its own page, as an older browser says it", []string{"Origin", own}, true},
		{"no page, by a browser", []string{site, "none"}, true},
		{"its own page, with no Origin", []string{site, "same-origin"}, true},
		{"no browser", nil, true},
		{"a neighbor under the same domain", []string{"Origin", neighbor, site, "same-site"}, false},
		{"a neighbor, as an older browser says it", []string{"Origin", neighbor}, false},
		{"a host that begins the same", []string{"Origin", own + ".evil.test"}, false},
		{"its host on another port", []string{"Origin", own + ":8443", site, "same-site"}, false},
		{"its host with no TLS", []string{"Origin", "http://p.test", site, "cross-site"}, false},
		{"a page with no origin", []string{"Origin", "null"}, false},
		{"two origins", []string{"Origin", own, "Origin", neighbor}, false},
		{"a neighbor, with no Origin", []string{site, "same-site"}, false},
		{"another site, with no Origin", []string{site, "cross-site"}, false},
	}
	for _, h2 := range []bool{false, true} {
		b, proto := w.in.browser(h2), map[bool]string{false: "HTTP/1.1", true: "HTTP/2.0"}[h2]
		for _, c := range cases {
			want, reach := 403, int64(0)
			if c.passes {
				want, reach = 200, 3
			}
			before, headers := w.app.count("/act"), append([]string{"Cookie", cookie}, c.headers...)
			var err error
			for _, method := range []string{"POST", "PUT", "DELETE"} {
				g, e := fetch(b, method, own+"/act", nil, headers...)
				err = errors.Join(err, e, wants(method, fmt.Sprint(want, " ", proto), fmt.Sprint(g.status, " ", g.proto)))
				if !c.passes && !strings.Contains(g.body, "another origin") {
					err = errors.Join(err, fmt.Errorf("%s: it does not say why: %q", method, g.body))
				}
			}
			for _, method := range []string{"GET", "HEAD", "OPTIONS"} {
				g, e := fetch(b, method, own+"/read", nil, headers...)
				err = errors.Join(err, e, wants(method, 200, g.status))
			}
			check(fmt.Sprintf("%s: a request that acts, from %s: %d; one that reads: 200", proto, c.name, want),
				errors.Join(err, wants("reached the app", before+reach, w.app.count("/act"))))
			if !h2 {
				ws, _, s, err := w.in.socket("p.test", "/ws", headers...)
				if ws != nil {
					ws.Close()
				}
				want := map[bool]int{true: 101, false: 403}[c.passes]
				check(fmt.Sprintf("a WebSocket, from %s: %d", c.name, want), errors.Join(err, wants("status", want, s)))
			}
		}
		g, err := fetch(b, "POST", "https://a.test/act", nil, "Origin", neighbor, site, "same-site")
		check(proto+": a public route takes them from any page", errors.Join(err, wants("status", 200, g.status)))
	}
	ws, _, s, err := w.in.socket("a.test", "/ws", "Origin", neighbor)
	if ws != nil {
		ws.Close()
	}
	check("and a WebSocket", errors.Join(err, wants("status", 101, s)))
	forwarded := func(origin string) string {
		s, _, err := w.in.say("p.test", "POST /act HTTP/1.1\r\nHost: p.test:8443\r\nContent-Length: 0\r\nCookie: "+cookie+"\r\nOrigin: "+origin+"\r\n\r\n", 300*time.Millisecond)
		return fmt.Sprint(s, err)
	}
	check("through a forwarded port, its own origin has that port", wants("statuses", "[200] <nil> [403] <nil>", forwarded(own+":8443")+" "+forwarded(own)))
}
