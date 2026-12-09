// Command attack is the independent verifier's attack driver for stage 1
// (verify/REPORT.md). Each subcommand starts its own servers in a fresh
// directory under -work, runs one attack and prints what happened. It talks
// HTTP to the server directly, so it does not share the client's code.
//
//	attack -bin /path/to/nextgen -work /var/tmp/x <attack>
//
// Attacks: fail, kills, abandon, writers, fairsim, fair, kinds, hooks, budget, fixes, and from
// the second pass fairsim2, fair2, limits, dbdamage, reqid.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

var (
	bin  = flag.String("bin", "nextgen", "the nextgen binary")
	work = flag.String("work", "/var/tmp/attack", "a directory for servers")
)

func main() {
	flag.Parse()
	attacks := map[string]func() bool{
		"fail": attackFail, "kills": attackKills, "abandon": attackAbandon, "writers": attackWriters,
		"fairsim": attackFairSim, "fair": attackFair, "kinds": attackKinds, "hooks": attackHooks, "budget": attackBudget,
		"fixes": attackFixes, // added by the builder after verification
		// The second pass, at f285bcb.
		"fairsim2": attackFairSim2, "fair2": attackFair2, "limits": attackLimits, "dbdamage": attackDBDamage, "reqid": attackReqID,
	}
	// The stage 2 pass (REPORT-stage2.md): each file registers its attacks in stage2Attacks.
	for k, f := range stage2Attacks {
		attacks[k] = f
	}
	if flag.NArg() != 1 || attacks[flag.Arg(0)] == nil {
		fmt.Fprintln(os.Stderr, "usage: attack -bin B -work W fail|kills|abandon|writers|fairsim|fair|kinds|hooks|budget|fixes|fairsim2|fair2|limits|dbdamage|reqid, or a stage 2 attack (REPORT-stage2.md)")
		os.Exit(2)
	}
	os.MkdirAll(*work, 0o755)
	if attacks[flag.Arg(0)]() {
		fmt.Println("RESULT: the claim held")
	} else {
		fmt.Println("RESULT: the claim broke (see BROKE lines)")
	}
}

func say(format string, a ...any) { fmt.Printf(format+"\n", a...) }

// broke records a broken claim. ok is the running verdict.
func broke(ok *bool, format string, a ...any) {
	*ok = false
	fmt.Printf("BROKE: "+format+"\n", a...)
}

func newID() string { return ident.New().String() }

// --- servers ---

type server struct {
	dir, tokens string
	env, flags  []string
	cmd         *exec.Cmd
	base        string
	errLog      string
}

func newServer(name string, tokens string, env []string, flags ...string) *server {
	d := filepath.Join(*work, name)
	os.RemoveAll(d)
	os.MkdirAll(d, 0o755)
	return &server{dir: filepath.Join(d, "data"), tokens: tokens, env: env, flags: flags, errLog: filepath.Join(d, "server.err")}
}

func (s *server) start() {
	os.MkdirAll(s.dir, 0o755)
	os.Remove(filepath.Join(s.dir, "nextgen.addr"))
	args := append([]string{"server", "--dir", s.dir, "--tokens", s.tokens}, s.flags...)
	s.cmd = exec.Command(*bin, args...)
	s.cmd.Env = append(os.Environ(), s.env...)
	ef, _ := os.OpenFile(s.errLog, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	s.cmd.Stderr = ef
	s.cmd.Stdout = ef
	if err := s.cmd.Start(); err != nil {
		panic(err)
	}
	done := make(chan struct{})
	go func() { s.cmd.Wait(); close(done) }()
	for i := 0; i < 600; i++ {
		if b, err := os.ReadFile(filepath.Join(s.dir, "nextgen.addr")); err == nil && len(bytes.TrimSpace(b)) > 0 {
			s.base = "http://" + strings.TrimSpace(string(b))
			return
		}
		select {
		case <-done:
			panic("server exited while starting; see " + s.errLog)
		case <-time.After(50 * time.Millisecond):
		}
	}
	panic("server not ready in 30 s")
}

func (s *server) kill9() {
	if s.cmd != nil && s.cmd.Process != nil {
		s.cmd.Process.Signal(syscall.SIGKILL)
		for i := 0; i < 200 && s.alive(); i++ {
			time.Sleep(10 * time.Millisecond)
		}
	}
}

func (s *server) stop() {
	if s.cmd != nil && s.cmd.Process != nil {
		s.cmd.Process.Signal(syscall.SIGTERM)
		for i := 0; i < 500 && s.alive(); i++ {
			time.Sleep(10 * time.Millisecond)
		}
		s.kill9()
	}
}

func (s *server) alive() bool {
	return s.cmd != nil && s.cmd.ProcessState == nil && s.cmd.Process.Signal(syscall.Signal(0)) == nil
}

// tokens makes a token file with one token per principal ("person" or "person/agent"), and
// returns the file and the tokens by principal.
func makeTokens(name string, who ...string) (string, map[string]string) {
	d := filepath.Join(*work, name+"-tokens")
	os.RemoveAll(d)
	os.MkdirAll(d, 0o700)
	f := filepath.Join(d, "tokens")
	out := map[string]string{}
	for _, w := range who {
		person, agent, _ := strings.Cut(w, "/")
		args := []string{"token", "add", "--file", f, "--person", person, "--role", "admin"}
		if agent != "" {
			args = append(args, "--agent", agent)
		}
		b, err := exec.Command(*bin, args...).Output()
		if err != nil {
			panic(fmt.Sprintf("token add %s: %v", w, err))
		}
		lines := strings.Split(strings.TrimSpace(string(b)), "\n")
		out[w] = strings.TrimSpace(lines[len(lines)-1])
	}
	return f, out
}

// --- the API ---

type client struct {
	s   *server
	tok string
	h   *http.Client
}

func (s *server) as(tok string) *client {
	return &client{s: s, tok: tok, h: &http.Client{Timeout: 60 * time.Second, Transport: &http.Transport{MaxIdleConnsPerHost: 64}}}
}

// call sends one request. A transport error is returned as err; any HTTP status is not.
func (c *client) call(method, path string, body any) (int, []byte, error) {
	var r io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, nil, err
		}
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, c.s.base+path, r)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.tok)
	resp, err := c.h.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	return resp.StatusCode, b, err
}

type chg struct {
	Op     string         `json:"op"`
	Kind   string         `json:"kind"`
	Name   string         `json:"name"`
	Fields map[string]any `json:"fields,omitempty"`
}

func put(kind, name string, fields map[string]any) chg {
	return chg{Op: "put", Kind: kind, Name: name, Fields: fields}
}
func del(kind, name string) chg { return chg{Op: "delete", Kind: kind, Name: name} }

func wl(name string, calls ...string) chg {
	if calls == nil {
		calls = []string{}
	}
	return put("workload", name, map[string]any{"image": "docker.io/library/busybox:1.37", "calls": calls})
}

type result struct {
	Changeset string `json:"changeset"`
	Approval  string `json:"approval"`
	Index     any    `json:"index"`
	Objects   []struct {
		Op, Kind, Name, ID string
	} `json:"objects"`
	Outcomes  int  `json:"outcomes"`
	Replayed  bool `json:"replayed"`
	Unchanged bool `json:"unchanged"`
	// A refusal's body.
	Error      string `json:"error"`
	Rejections []struct {
		Code, Object, Message string
	} `json:"rejections"`
}

func (r result) codes() string {
	var cs []string
	for _, x := range r.Rejections {
		cs = append(cs, x.Code)
	}
	if len(cs) == 0 && r.Error != "" {
		if i := strings.Index(r.Error, "error["); i >= 0 {
			return r.Error[i+6 : i+11]
		}
	}
	return strings.Join(cs, ",")
}

func (r result) short() string {
	if r.Error != "" {
		e := r.Error
		if len(e) > 300 {
			e = e[:300] + "..."
		}
		return e
	}
	var b strings.Builder
	switch {
	case r.Replayed:
		b.WriteString("replayed")
	case r.Unchanged:
		b.WriteString("unchanged")
	default:
		b.WriteString("committed")
	}
	if r.Changeset != "" {
		b.WriteString(" changeset " + r.Changeset)
	}
	if r.Approval != "" {
		b.WriteString(" approval " + r.Approval)
	}
	return b.String()
}

func tpath(t string) string {
	if t == "root" || strings.HasPrefix(t, "root/") {
		return t
	}
	return "root/" + t
}

func (c *client) apply(tenant, reqID string, changes ...chg) (int, result, error) {
	body := map[string]any{"tenant": tpath(tenant), "changeset": map[string]any{"changes": changes}}
	if reqID != "" {
		body["request_id"] = reqID
	}
	return c.post("/v1/apply", body)
}

func (c *client) applyApproval(tenant, reqID, approval string) (int, result, error) {
	body := map[string]any{"tenant": tpath(tenant), "approval": approval}
	if reqID != "" {
		body["request_id"] = reqID
	}
	return c.post("/v1/apply", body)
}

func (c *client) approve(tenant, reqID string, changes ...chg) (int, result, error) {
	body := map[string]any{"tenant": tpath(tenant), "changeset": map[string]any{"changes": changes}}
	if reqID != "" {
		body["request_id"] = reqID
	}
	return c.post("/v1/approve", body)
}

func (c *client) post(path string, body any) (int, result, error) {
	code, b, err := c.call("POST", path, body)
	var r result
	if err == nil {
		json.Unmarshal(b, &r)
		if code/100 != 2 && r.Error == "" {
			r.Error = strings.TrimSpace(string(b))
		}
	}
	return code, r, err
}

// must applies and fails the program unless it committed or was unchanged.
func (c *client) must(tenant string, changes ...chg) result {
	code, r, err := c.apply(tenant, "", changes...)
	if err != nil || code != 200 {
		panic(fmt.Sprintf("apply in %s: %d %v %s", tenant, code, err, r.short()))
	}
	return r
}

func (c *client) tenant(name string, parent string) {
	c.must(parent, put("tenant", name, map[string]any{"description": "attack"}))
}

func (c *client) status() map[string]float64 {
	_, b, err := c.call("GET", "/v1/status", nil)
	out := map[string]float64{}
	if err != nil {
		return out
	}
	var figs []struct {
		Name  string `json:"name"`
		Value any    `json:"value"`
	}
	json.Unmarshal(b, &figs)
	for _, f := range figs {
		switch v := f.Value.(type) {
		case float64:
			out[f.Name] = v
		case string:
			var x float64
			if _, err := fmt.Sscan(v, &x); err == nil {
				out[f.Name] = x
			}
		}
	}
	return out
}

type object struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Writer string `json:"writer"`
	State  string `json:"state"`
	Refs   []struct {
		Field, Name, Target string
	} `json:"refs"`
	Fields []struct {
		Name  string          `json:"name"`
		Value json.RawMessage `json:"value"`
	} `json:"fields"`
}

func (c *client) get(tenant, kind, name string) (object, int) {
	code, b, err := c.call("GET", "/v1/object?tenant="+tpath(tenant)+"&kind="+kind+"&name="+name, nil)
	var o object
	if err == nil {
		json.Unmarshal(b, &o)
	}
	return o, code
}

func (c *client) list(tenant, kind string) []object {
	_, b, _ := c.call("GET", "/v1/objects?tenant="+tpath(tenant)+"&kind="+kind, nil)
	var out []object
	json.Unmarshal(b, &out)
	return out
}

type csRec struct {
	ID        string `json:"id"`
	Writer    string `json:"writer"`
	Actor     string `json:"actor"`
	RequestID string `json:"request_id"`
	Changes   int    `json:"changes"`
	Outcomes  int    `json:"outcomes"`
}

func (c *client) changesets(tenant string) []csRec {
	_, b, _ := c.call("GET", "/v1/changesets?tenant="+tpath(tenant), nil)
	var out []csRec
	json.Unmarshal(b, &out)
	return out
}

func (c *client) withoutOutcomes() int {
	_, b, _ := c.call("GET", "/v1/check/outcomes", nil)
	var r struct {
		W int `json:"without_outcomes"`
	}
	r.W = -1
	json.Unmarshal(b, &r)
	return r.W
}

// invariants checks failed_entries and changesets without outcomes.
func invariants(ok *bool, c *client, when string) {
	st := c.status()
	f, has := st["failed_entries"]
	if !has {
		broke(ok, "%s: status has no failed_entries", when)
	} else if f != 0 {
		broke(ok, "%s: failed_entries is %v", when, f)
	}
	if w := c.withoutOutcomes(); w != 0 {
		broke(ok, "%s: changesets without outcomes: %d", when, w)
	}
	say("%s: failed_entries %v, last %v, changesets without outcomes %d", when, st["failed_entries"], st["last"], c.withoutOutcomes())
}

func tail(path string, n int) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	var lines []string
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		lines = append(lines, sc.Text())
		if len(lines) > n {
			lines = lines[1:]
		}
	}
	return strings.Join(lines, "\n")
}
