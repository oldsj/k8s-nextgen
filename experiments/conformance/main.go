// Command conformance runs conformance cases, written as data, against a control plane's
// HTTP API. It speaks only that API: it imports none of the first build's packages and runs
// no nextgen command. Each case runs in fresh tenants of its own. See README.md for the
// format.
//
//	conformance -addr http://127.0.0.1:PORT [-token-file FILE] CASE.json...
//
// The token is read from -token-file, or else from $NEXTGEN_TOKEN. It prints PASS or FAIL
// for each case, with each figure that differed, and exits 1 when any case fails.
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Case is one case file.
type Case struct {
	Case      string   `json:"case"`
	Invariant string   `json:"invariant"`
	Tenants   []string `json:"tenants"`
	Setup     []Step   `json:"setup"`
	Test      Step     `json:"test"`
	After     []Step   `json:"after"`
	Expect    Expect   `json:"expect"`
}

// Step is one request to the API.
type Step struct {
	Method  string            `json:"method"`
	Path    string            `json:"path"`
	Query   map[string]string `json:"query"`
	Body    json.RawMessage   `json:"body"`
	Save    string            `json:"save"`
	Outcome string            `json:"outcome"` // a setup or after step: "accepted" (the default), "refused" or "any"
}

// Expect is the outcome of the request under test, as named figures.
type Expect struct {
	Outcome string     `json:"outcome"` // "accepted", "refused" or "any"
	Codes   []string   `json:"codes"`   // when refused: the rejections' codes, as a set
	Objects []ObjExp   `json:"objects"`
	Indexes []IndexExp `json:"indexes"`
	Figures []FigExp   `json:"figures"`
}

// ObjExp is an object that must or must not exist after the test, now or as of an index.
type ObjExp struct {
	Tenant string                     `json:"tenant"`
	Kind   string                     `json:"kind"`
	Name   string                     `json:"name"`
	At     string                     `json:"at"`
	Exists *bool                      `json:"exists"`
	ID     string                     `json:"id"`
	State  string                     `json:"state"`
	Fields map[string]json.RawMessage `json:"fields"`
	Refs   []RefExp                   `json:"refs"`
}

// RefExp is one reference an object holds. Target null is a reference that does not resolve.
type RefExp struct {
	Field  string  `json:"field"`
	Pos    int     `json:"pos"`
	Name   string  `json:"name"`
	Target *string `json:"target"`
}

// IndexExp is a figure read just before and just after the request under test.
type IndexExp struct {
	Figure string `json:"figure"` // "store.last", "tenant.changesets" or "object.index"
	Tenant string `json:"tenant"`
	Kind   string `json:"kind"`
	Name   string `json:"name"`
	Moves  bool   `json:"moves"`
	By     *int64 `json:"by"`
}

// FigExp compares a saved value with a literal, or with another saved value.
type FigExp struct {
	Figure string          `json:"figure"` // a path into a saved result: "test.replayed"
	Equals json.RawMessage `json:"equals"`
	SameAs string          `json:"same_as"` // a path to another list, compared as a set of Keys
	Keys   []string        `json:"keys"`
}

type client struct {
	base  string
	token string
	http  *http.Client
}

type reply struct {
	status int
	body   any
	raw    []byte
}

func (c *client) do(method, path string, query map[string]string, body []byte) (reply, error) {
	u := c.base + path
	if len(query) > 0 {
		q := url.Values{}
		for k, v := range query {
			q.Set(k, v)
		}
		u += "?" + q.Encode()
	}
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, u, rd)
	if err != nil {
		return reply{}, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return reply{}, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return reply{}, err
	}
	r := reply{status: resp.StatusCode, raw: raw}
	if len(bytes.TrimSpace(raw)) > 0 {
		if err := json.Unmarshal(raw, &r.body); err != nil {
			return r, fmt.Errorf("%s %s: status %d, the body is not JSON: %.200s", method, path, resp.StatusCode, raw)
		}
	}
	return r, nil
}

// outcome reads a reply as accepted or refused, and the refusal's diagnosis codes. A plan
// is refused when it lists rejections, though its status is 200.
func outcome(r reply) (string, []string) {
	var codes []string
	if m, ok := r.body.(map[string]any); ok {
		if rs, ok := m["rejections"].([]any); ok {
			for _, x := range rs {
				if xm, ok := x.(map[string]any); ok {
					if c, ok := xm["code"].(string); ok {
						codes = append(codes, c)
					}
				}
			}
		}
	}
	if r.status >= 400 || len(codes) > 0 {
		return "refused", codes
	}
	return "accepted", nil
}

// run is one case's state: its saved results and its fresh identities.
type run struct {
	c     *client
	saved map[string]any
	fresh map[string]string
	diffs []string
}

func (r *run) differ(format string, a ...any) { r.diffs = append(r.diffs, fmt.Sprintf(format, a...)) }

// lookup follows a path such as "test.objects.0.id" through the saved results. A list
// element is chosen by its position (-1 is the last), or by "name=VALUE": the first element
// whose "name" is VALUE (an object's fields).
func (r *run) lookup(path string) (any, error) {
	parts := strings.Split(path, ".")
	v, ok := r.saved[parts[0]]
	if !ok {
		return nil, fmt.Errorf("nothing saved as %q", parts[0])
	}
	for _, p := range parts[1:] {
		switch x := v.(type) {
		case map[string]any:
			v, ok = x[p]
			if !ok {
				return nil, fmt.Errorf("%s: no %q", path, p)
			}
		case []any:
			if k, want, isSel := strings.Cut(p, "="); isSel {
				found := false
				for _, e := range x {
					if em, ok := e.(map[string]any); ok && fmt.Sprint(em[k]) == want {
						v, found = e, true
						break
					}
				}
				if !found {
					return nil, fmt.Errorf("%s: no element with %s", path, p)
				}
				continue
			}
			i, err := strconv.Atoi(p)
			if err != nil {
				return nil, fmt.Errorf("%s: %q is not a position in a list", path, p)
			}
			if i < 0 {
				i += len(x)
			}
			if i < 0 || i >= len(x) {
				return nil, fmt.Errorf("%s: position %s of a list of %d", path, p, len(x))
			}
			v = x[i]
		default:
			return nil, fmt.Errorf("%s: %q is past a value", path, p)
		}
	}
	return v, nil
}

// subst replaces each string "$PATH" with the saved value it names, and "$new:NAME" with an
// identity made once per name in the case.
func (r *run) subst(v any) (any, error) {
	switch x := v.(type) {
	case string:
		if name, ok := strings.CutPrefix(x, "$new:"); ok {
			if id, ok := r.fresh[name]; ok {
				return id, nil
			}
			id := newID()
			r.fresh[name] = id
			return id, nil
		}
		if p, ok := strings.CutPrefix(x, "$"); ok {
			return r.lookup(p)
		}
		return x, nil
	case map[string]any:
		out := map[string]any{}
		for k, e := range x {
			s, err := r.subst(e)
			if err != nil {
				return nil, err
			}
			out[k] = s
		}
		return out, nil
	case []any:
		out := make([]any, len(x))
		for i, e := range x {
			s, err := r.subst(e)
			if err != nil {
				return nil, err
			}
			out[i] = s
		}
		return out, nil
	}
	return v, nil
}

func (r *run) substString(s string) (string, error) {
	v, err := r.subst(s)
	if err != nil {
		return "", err
	}
	if str, ok := v.(string); ok {
		return str, nil
	}
	return fmt.Sprint(v), nil
}

func (r *run) substRaw(raw json.RawMessage) (any, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		return nil, err
	}
	return r.subst(v)
}

// step sends one step's request and saves its reply.
func (r *run) step(s Step) (reply, error) {
	q := map[string]string{}
	for k, v := range s.Query {
		x, err := r.substString(v)
		if err != nil {
			return reply{}, err
		}
		q[k] = x
	}
	var body []byte
	if len(s.Body) > 0 {
		v, err := r.substRaw(s.Body)
		if err != nil {
			return reply{}, err
		}
		if body, err = json.Marshal(v); err != nil {
			return reply{}, err
		}
	}
	m := s.Method
	if m == "" {
		m = "POST"
		if body == nil {
			m = "GET"
		}
	}
	rep, err := r.c.do(m, s.Path, q, body)
	if err != nil {
		return rep, err
	}
	if s.Save != "" {
		r.saved[s.Save] = rep.body
	}
	return rep, nil
}

func (r *run) steps(what string, ss []Step) error {
	for i, s := range ss {
		rep, err := r.step(s)
		if err != nil {
			return fmt.Errorf("%s step %d (%s): %v", what, i+1, s.Path, err)
		}
		want := s.Outcome
		if want == "" {
			want = "accepted"
		}
		if got, codes := outcome(rep); want != "any" && got != want {
			return fmt.Errorf("%s step %d (%s): outcome %s (status %d, codes %v), want %s", what, i+1, s.Path, got, rep.status, codes, want)
		}
	}
	return nil
}

// settle waits until the store's last index holds still for 750 ms (at most 10 s), so a
// controller's decision from the setup does not land between the two reads of a figure.
func (r *run) settle() error {
	last, err := r.statusFigure("last")
	if err != nil {
		return err
	}
	still := time.Now()
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); {
		time.Sleep(150 * time.Millisecond)
		now, err := r.statusFigure("last")
		if err != nil {
			return err
		}
		if now != last {
			last, still = now, time.Now()
			continue
		}
		if time.Since(still) >= 750*time.Millisecond {
			return nil
		}
	}
	return errors.New("the store's last index did not hold still for 750 ms within 10 s")
}

func (r *run) statusFigure(name string) (any, error) {
	rep, err := r.c.do("GET", "/v1/status", nil, nil)
	if err != nil {
		return nil, err
	}
	figs, ok := rep.body.([]any)
	if !ok {
		return nil, fmt.Errorf("GET /v1/status: status %d, not a list of figures", rep.status)
	}
	for _, f := range figs {
		if m, ok := f.(map[string]any); ok && m["name"] == name {
			return m["value"], nil
		}
	}
	return nil, fmt.Errorf("GET /v1/status has no figure %q", name)
}

func (r *run) object(tenant, kind, name, at string) (map[string]any, bool, error) {
	q := map[string]string{"tenant": tenant, "kind": kind, "name": name}
	if at != "" {
		q["at"] = at
	}
	rep, err := r.c.do("GET", "/v1/object", q, nil)
	if err != nil {
		return nil, false, err
	}
	if rep.status == http.StatusNotFound {
		return nil, false, nil
	}
	m, ok := rep.body.(map[string]any)
	if rep.status != http.StatusOK || !ok {
		return nil, false, fmt.Errorf("GET /v1/object %s %s %s: status %d: %.200s", tenant, kind, name, rep.status, rep.raw)
	}
	return m, true, nil
}

// indexFigure reads one figure of Expect.Indexes.
func (r *run) indexFigure(x IndexExp) (any, error) {
	switch x.Figure {
	case "store.last":
		return r.statusFigure("last")
	case "tenant.changesets":
		rep, err := r.c.do("GET", "/v1/changesets", map[string]string{"tenant": x.Tenant}, nil)
		if err != nil {
			return nil, err
		}
		l, ok := rep.body.([]any)
		if !ok {
			return nil, fmt.Errorf("GET /v1/changesets %s: status %d: %.200s", x.Tenant, rep.status, rep.raw)
		}
		return float64(len(l)), nil
	case "object.index":
		o, ok, err := r.object(x.Tenant, x.Kind, x.Name, "")
		if err != nil || !ok {
			return "absent", err
		}
		return o["index"], nil
	}
	return nil, fmt.Errorf("no index figure %q", x.Figure)
}

func indexName(x IndexExp) string {
	switch x.Figure {
	case "tenant.changesets":
		return x.Figure + "[" + x.Tenant + "]"
	case "object.index":
		return x.Figure + "[" + x.Tenant + " " + x.Kind + " " + x.Name + "]"
	}
	return x.Figure
}

func show(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return fmt.Sprint(v)
	}
	return string(b)
}

// same compares two JSON values; numbers compare as numbers.
func same(a, b any) bool { return reflect.DeepEqual(norm(a), norm(b)) }

func norm(v any) any {
	b, _ := json.Marshal(v)
	var out any
	json.Unmarshal(b, &out)
	return out
}

func (r *run) checkObject(x ObjExp) error {
	tenant, err := r.substString(x.Tenant)
	if err != nil {
		return err
	}
	at, err := r.substString(x.At)
	if err != nil {
		return err
	}
	where := fmt.Sprintf("object[%s %s %s]", tenant, x.Kind, x.Name)
	if at != "" {
		where = fmt.Sprintf("object[%s %s %s at %s]", tenant, x.Kind, x.Name, at)
	}
	o, ok, err := r.object(tenant, x.Kind, x.Name, at)
	if err != nil {
		return err
	}
	want := x.Exists == nil || *x.Exists
	if ok != want {
		r.differ("%s.exists: got %v, want %v", where, ok, want)
		return nil
	}
	if !ok {
		return nil
	}
	if x.ID != "" {
		id, err := r.substString(x.ID)
		if err != nil {
			return err
		}
		if o["id"] != id {
			r.differ("%s.id: got %v, want %s", where, o["id"], id)
		}
	}
	if x.State != "" && o["state"] != x.State {
		r.differ("%s.state: got %v, want %s", where, o["state"], x.State)
	}
	fields := map[string]any{}
	if fl, ok := o["fields"].([]any); ok {
		for _, f := range fl {
			if fm, ok := f.(map[string]any); ok {
				fields[fmt.Sprint(fm["name"])] = fm["value"]
			}
		}
	}
	names := make([]string, 0, len(x.Fields))
	for n := range x.Fields {
		names = append(names, n)
	}
	sort.Strings(names)
	for _, n := range names {
		w, err := r.substRaw(x.Fields[n])
		if err != nil {
			return err
		}
		got, has := fields[n]
		if !has {
			r.differ("%s.fields.%s: absent, want %s", where, n, show(w))
			continue
		}
		if !same(got, w) {
			r.differ("%s.fields.%s: got %s, want %s", where, n, show(got), show(w))
		}
	}
	if x.Refs != nil {
		var got, want []string
		if rl, ok := o["refs"].([]any); ok {
			for _, e := range rl {
				m, _ := e.(map[string]any)
				t := "unresolved"
				if s, ok := m["target"].(string); ok && s != "" {
					t = s
				}
				got = append(got, fmt.Sprintf("%v[%v] -> %v %s", m["field"], m["pos"], m["name"], t))
			}
		}
		for _, e := range x.Refs {
			t := "unresolved"
			if e.Target != nil {
				if t, err = r.substString(*e.Target); err != nil {
					return err
				}
			}
			want = append(want, fmt.Sprintf("%s[%d] -> %s %s", e.Field, e.Pos, e.Name, t))
		}
		sort.Strings(got)
		sort.Strings(want)
		if !slicesEqual(got, want) {
			r.differ("%s.refs: got %v, want %v", where, got, want)
		}
	}
	return nil
}

func slicesEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// keyed projects a list of objects onto keys, sorted: a set to compare.
func keyed(v any, keys []string) ([]string, error) {
	l, ok := v.([]any)
	if !ok {
		return nil, fmt.Errorf("not a list: %s", show(v))
	}
	var out []string
	for _, e := range l {
		m, ok := e.(map[string]any)
		if !ok {
			return nil, fmt.Errorf("an element is not an object: %s", show(e))
		}
		parts := make([]string, len(keys))
		for i, k := range keys {
			parts[i] = fmt.Sprint(m[k])
		}
		out = append(out, strings.Join(parts, " "))
	}
	sort.Strings(out)
	return out, nil
}

func (r *run) checkFigure(x FigExp) error {
	got, err := r.lookup(x.Figure)
	if err != nil {
		r.differ("%s: %v", x.Figure, err)
		return nil
	}
	if x.SameAs != "" {
		other, err := r.lookup(x.SameAs)
		if err != nil {
			r.differ("%s: %v", x.SameAs, err)
			return nil
		}
		a, err := keyed(got, x.Keys)
		if err != nil {
			r.differ("%s: %v", x.Figure, err)
			return nil
		}
		b, err := keyed(other, x.Keys)
		if err != nil {
			r.differ("%s: %v", x.SameAs, err)
			return nil
		}
		if !slicesEqual(a, b) {
			r.differ("%s by %v: got %v, want those of %s, %v", x.Figure, x.Keys, a, x.SameAs, b)
		}
		return nil
	}
	want, err := r.substRaw(x.Equals)
	if err != nil {
		r.differ("%s: the expected value: %v", x.Figure, err)
		return nil
	}
	if !same(got, want) {
		r.differ("%s: got %s, want %s", x.Figure, show(got), show(want))
	}
	return nil
}

// runCase runs one case. It returns the figures that differed, or an error when the case
// could not be run to its checks.
func runCase(c *client, tag string, cs *Case) ([]string, error) {
	r := &run{c: c, saved: map[string]any{}, fresh: map[string]string{}}
	for _, t := range cs.Tenants {
		body := fmt.Sprintf(`{"tenant":"root","changeset":{"changes":[{"op":"put","kind":"tenant","name":%q,"fields":{}}]}}`, tag+"-"+t)
		rep, err := c.do("POST", "/v1/apply", nil, []byte(body))
		if err != nil {
			return nil, fmt.Errorf("tenant %s: %v", t, err)
		}
		if got, codes := outcome(rep); got != "accepted" {
			return nil, fmt.Errorf("tenant %s: refused (status %d, codes %v)", t, rep.status, codes)
		}
		r.saved["tenant_"+t] = rep.body
	}
	if err := r.steps("setup", cs.Setup); err != nil {
		return nil, err
	}
	if err := r.settle(); err != nil {
		return nil, err
	}
	before := make([]any, len(cs.Expect.Indexes))
	for i, x := range cs.Expect.Indexes {
		v, err := r.indexFigure(x)
		if err != nil {
			return nil, err
		}
		before[i] = v
	}
	cs.Test.Save = "test"
	rep, err := r.step(cs.Test)
	if err != nil {
		return nil, fmt.Errorf("the test request: %v", err)
	}
	for i, x := range cs.Expect.Indexes {
		v, err := r.indexFigure(x)
		if err != nil {
			return nil, err
		}
		moved := !same(v, before[i])
		if moved != x.Moves {
			r.differ("%s.moves: got %v (%s -> %s), want %v", indexName(x), moved, show(before[i]), show(v), x.Moves)
		} else if x.By != nil {
			a, okA := before[i].(float64)
			b, okB := v.(float64)
			if !okA || !okB || int64(b-a) != *x.By {
				r.differ("%s.by: got %s -> %s, want a move of %d", indexName(x), show(before[i]), show(v), *x.By)
			}
		}
	}
	got, codes := outcome(rep)
	if w := cs.Expect.Outcome; w != "" && w != "any" && got != w {
		r.differ("outcome: got %s (status %d), want %s", got, rep.status, w)
	}
	if cs.Expect.Codes != nil {
		a := append([]string(nil), codes...)
		b := append([]string(nil), cs.Expect.Codes...)
		sort.Strings(a)
		sort.Strings(b)
		if !slicesEqual(a, b) {
			extra := ""
			if len(codes) == 0 && rep.status >= 400 {
				extra = " (the refusal carries no structured code)"
			}
			r.differ("codes: got %v, want %v%s", a, b, extra)
		}
	}
	for _, x := range cs.Expect.Objects {
		if err := r.checkObject(x); err != nil {
			return nil, err
		}
	}
	// The after steps run once the objects are checked: their saved replies feed the figures,
	// and they may clean up what the case left in the root tenant.
	if err := r.steps("after", cs.After); err != nil {
		return nil, err
	}
	for _, x := range cs.Expect.Figures {
		if err := r.checkFigure(x); err != nil {
			return nil, err
		}
	}
	return r.diffs, nil
}

func newID() string {
	var b [16]byte
	rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b[:])
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

// load reads a case file, with each "{run}" replaced by the case's tag and each "{t:NAME}"
// by the path of its fresh tenant NAME.
func load(path, tag string) (*Case, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var probe struct {
		Tenants []string `json:"tenants"`
	}
	if err := json.Unmarshal(b, &probe); err != nil {
		return nil, fmt.Errorf("%s: %v", path, err)
	}
	s := strings.ReplaceAll(string(b), "{run}", tag)
	for _, t := range probe.Tenants {
		s = strings.ReplaceAll(s, "{t:"+t+"}", "root/"+tag+"-"+t)
	}
	if i := strings.Index(s, "{t:"); i >= 0 {
		return nil, fmt.Errorf("%s: a tenant placeholder names no tenant in \"tenants\": %.20s", path, s[i:])
	}
	dec := json.NewDecoder(strings.NewReader(s))
	dec.DisallowUnknownFields()
	var cs Case
	if err := dec.Decode(&cs); err != nil {
		return nil, fmt.Errorf("%s: %v", path, err)
	}
	if cs.Case == "" {
		cs.Case = strings.TrimSuffix(filepath.Base(path), ".json")
	}
	return &cs, nil
}

func main() {
	addr := flag.String("addr", "", "the control plane's base address, http://IP:PORT")
	tokenFile := flag.String("token-file", "", "a file holding the bearer token (default $NEXTGEN_TOKEN)")
	flag.Parse()
	token := os.Getenv("NEXTGEN_TOKEN")
	if *tokenFile != "" {
		b, err := os.ReadFile(*tokenFile)
		if err != nil {
			fmt.Fprintln(os.Stderr, "conformance:", err)
			os.Exit(2)
		}
		token = strings.TrimSpace(string(b))
	}
	if *addr == "" || token == "" || flag.NArg() == 0 {
		fmt.Fprintln(os.Stderr, "usage: conformance -addr http://IP:PORT [-token-file FILE] CASE.json...")
		os.Exit(2)
	}
	c := &client{base: strings.TrimSuffix(*addr, "/"), token: token, http: &http.Client{Timeout: 30 * time.Second}}
	var rb [3]byte
	rand.Read(rb[:])
	runTag := "c" + hex.EncodeToString(rb[:])
	pass := 0
	for i, path := range flag.Args() {
		tag := fmt.Sprintf("%s-%d", runTag, i+1)
		cs, err := load(path, tag)
		if err != nil {
			fmt.Printf("FAIL %s: the case does not load: %v\n", filepath.Base(path), err)
			continue
		}
		diffs, err := runCase(c, tag, cs)
		switch {
		case err != nil:
			fmt.Printf("FAIL %s: not run to its checks: %v\n", cs.Case, err)
		case len(diffs) > 0:
			fmt.Printf("FAIL %s\n", cs.Case)
			for _, d := range diffs {
				fmt.Printf("    %s\n", d)
			}
		default:
			pass++
			fmt.Printf("PASS %s\n", cs.Case)
		}
	}
	fmt.Printf("conformance: %d of %d cases pass\n", pass, flag.NArg())
	if pass != flag.NArg() {
		os.Exit(1)
	}
}
