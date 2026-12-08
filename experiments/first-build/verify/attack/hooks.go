package main

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"os/exec"
	"strings"
	"time"
)

// attackHooks: the test hook exists only with NEXTGEN_TEST_HOOKS=1, and no other route or
// request stops or corrupts the server.
func attackHooks() bool {
	ok := true
	tf, tok := makeTokens("hooks", "owner")
	b, err := exec.Command(*bin, "token", "add", "--file", tf, "--person", "reader", "--role", "reader").CombinedOutput()
	lines := strings.Split(strings.TrimSpace(string(b)), "\n")
	reader := strings.TrimSpace(lines[len(lines)-1])
	say("token add with role reader: %v; last line %q", err, firstLine(reader, ""))

	for _, env := range []string{"", "NEXTGEN_TEST_HOOKS=0", "NEXTGEN_TEST_HOOKS=true", "NEXTGEN_TEST_HOOKS=yes", "NEXTGEN_TEST_HOOKS= 1", "NEXTGEN_TEST_HOOKS=1"} {
		var e []string
		if env != "" {
			e = []string{env}
		}
		s := newServer("hooks", tf, e)
		s.start()
		o := s.as(tok["owner"])
		code, body, _ := o.call("POST", "/v1/test/crash", map[string]any{"point": "nope", "n": 1})
		say("%-26s POST /v1/test/crash (unknown point) -> HTTP %d %s", fmt.Sprintf("[%s]", env), code, firstLine(strings.TrimSpace(string(body)), ""))
		if env != "NEXTGEN_TEST_HOOKS=1" && code != 404 {
			broke(&ok, "with %q the crash route answered %d", env, code)
		}
		s.stop()
	}

	s := newServer("hooks", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	o.tenant("h", "root")
	rd := s.as(reader)
	nobody := s.as("")
	for _, c := range []struct {
		who    string
		cl     *client
		method string
		path   string
		body   any
	}{
		{"no token", nobody, "GET", "/v1/status", nil},
		{"no token", nobody, "POST", "/v1/apply", map[string]any{"tenant": "root/h"}},
		{"reader", rd, "GET", "/v1/status", nil},
		{"reader", rd, "POST", "/v1/apply", map[string]any{"tenant": "root/h", "changeset": map[string]any{"changes": []chg{wl("r")}}}},
		{"reader", rd, "POST", "/v1/snapshot", nil},
		{"owner", o, "GET", "/v1/test/crash", nil},
		{"owner", o, "POST", "/v1/debug", nil},
		{"owner", o, "GET", "/debug/pprof/", nil},
		{"owner", o, "POST", "/v1/apply", map[string]any{"tenant": "root/h", "changeset": map[string]any{"changes": []chg{wl("x")}}, "approval": "01a2571b-fa64-74a0-939f-4ecb2a22b9f0"}},
		{"owner", o, "POST", "/v1/apply", map[string]any{"tenant": "root/h", "request_id": "not-an-id", "changeset": map[string]any{"changes": []chg{wl("x")}}}},
		{"owner", o, "GET", "/v1/object?id=00000000-0000-0000-0000-000000000000&at=1.999999999999", nil},
		{"owner", o, "GET", "/v1/object?id=00000000-0000-0000-0000-000000000000&at=0.0", nil},
		{"owner", o, "GET", "/v1/history?id=00000000-0000-0000-0000-000000000000", nil},
		{"owner", o, "GET", "/v1/objects?tenant=root/h&kind=kind", nil},
		{"owner", o, "GET", "/v1/changesets?tenant=root/nope", nil},
		{"owner", o, "POST", "/v1/apply", map[string]any{"tenant": "root/../root", "changeset": map[string]any{"changes": []chg{wl("x")}}}},
		{"owner", o, "POST", "/v1/apply", map[string]any{"tenant": "root/h", "changeset": map[string]any{"changes": []chg{put("workload", "a'b", map[string]any{"image": "x"})}}}},
	} {
		code, body, err := c.cl.call(c.method, c.path, c.body)
		say("%-8s %-4s %-70s -> HTTP %d %v %s", c.who, c.method, c.path, code, err, firstLine(strings.TrimSpace(string(body)), ""))
	}
	// A body over the limit, and 1,001 changes.
	big := bytes.Repeat([]byte("x"), 9<<20)
	req, _ := http.NewRequest("POST", s.base+"/v1/apply", bytes.NewReader(append(append([]byte(`{"tenant":"root/h","changeset":{"changes":[{"op":"put","kind":"workload","name":"big","fields":{"image":"`), big...), []byte(`"}}]}}`)...)))
	req.Header.Set("Authorization", "Bearer "+tok["owner"])
	if resp, err := http.DefaultClient.Do(req); err == nil {
		rb, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		say("owner    POST a 9 MiB body -> HTTP %d %s", resp.StatusCode, firstLine(strings.TrimSpace(string(rb)), ""))
	} else {
		say("owner    POST a 9 MiB body -> %v", err)
	}
	var many []chg
	for i := 0; i < 1001; i++ {
		many = append(many, wl(fmt.Sprintf("m%d", i)))
	}
	code, r, _ := o.apply("h", "", many...)
	say("owner    apply 1,001 changes -> HTTP %d %s", code, firstLine(r.Error, r.short()))

	// 200 subscribers that never read, then is the server still writing?
	for i := 0; i < 200; i++ {
		go func() {
			c := s.as(tok["owner"])
			c.h.Timeout = 0
			req, _ := http.NewRequest("GET", s.base+"/v1/subscribe?from=1.1", nil)
			req.Header.Set("Authorization", "Bearer "+c.tok)
			resp, err := c.h.Do(req)
			if err == nil {
				time.Sleep(30 * time.Second)
				resp.Body.Close()
			}
		}()
	}
	time.Sleep(2 * time.Second)
	for i := 0; i < 300; i++ {
		o.must("h", wl(fmt.Sprintf("s%d", i)))
	}
	t0 := time.Now()
	code, r, _ = o.apply("h", "", wl("after-subs"))
	say("owner    apply with 200 stalled subscribers, after 300 more writes -> HTTP %d %s in %v", code, r.short(), time.Since(t0).Round(time.Millisecond))
	if !s.alive() {
		broke(&ok, "the server died: %s", tail(s.errLog, 5))
	}
	invariants(&ok, o, "after the route attacks")
	return ok
}
