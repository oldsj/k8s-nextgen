package main

// Second pass, at f285bcb: inputs admission accepts, looking for one the applier cannot apply.
// Every committed entry must apply: failed_entries stays 0, the server stays up, and what was
// written reads back.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

func attackLimits() bool {
	ok := true
	tf, tok := makeTokens("limits", "owner")
	s := newServer("limits", tf, nil)
	s.start()
	defer func() { s.stop() }()
	o := s.as(tok["owner"])
	o.tenant("lm", "root")
	failed := func() float64 { return o.status()["failed_entries"] }
	try := func(what, tenant string, ch ...chg) (int, result) {
		f0 := failed()
		code, r, err := o.apply(tenant, "", ch...)
		got := r.codes()
		if code == 200 {
			got = "committed"
		}
		say("%-74s -> HTTP %d %s", what, code, firstLine(r.Error, got))
		if err != nil {
			broke(&ok, "%s: %v", what, err)
		}
		if f := failed(); f != f0 {
			broke(&ok, "%s: failed_entries went from %v to %v", what, f0, f)
		}
		if !s.alive() {
			broke(&ok, "%s: the server died: %s", what, tail(s.errLog, 5))
			s.start()
			o = s.as(tok["owner"])
		}
		return code, r
	}
	field := func(obj object, name string) string {
		for _, f := range obj.Fields {
			if f.Name == name {
				return string(f.Value)
			}
		}
		return ""
	}

	// L1: names at and past their limits.
	n63 := "a" + strings.Repeat("b", 61) + "c"
	try("an object named with 63 characters", "lm", wl(n63))
	try("an object named with 64 characters", "lm", wl(n63+"d"))
	try("a tenant named with 63 characters", "lm", put("tenant", n63, map[string]any{"description": "x"}))
	f63 := "f" + strings.Repeat("x", 62)
	try("a kind and a field named with 63 characters", "lm", put("kind", f63, kindDef(fnote(f63))))
	try("  an object of it, with a 63-character name", "lm", put(f63, n63, map[string]any{f63: "x"}))
	k64 := f63 + "y"
	try("a kind named with 64 characters", "lm", put("kind", k64, kindDef(fnote("a"))))
	mk := "K" + strings.Repeat("k", 252)
	try("a workload whose env has a 253-character key", "lm", put("workload", "envkey", map[string]any{"image": "i", "env": map[string]any{mk: "v"}}))
	try("a workload whose env has a 254-character key", "lm", put("workload", "envkey2", map[string]any{"image": "i", "env": map[string]any{mk + "k": "v"}}))

	// L2: tenants nested deeper than the view's walk of 64.
	path := "lm"
	depth := 1
	deepOK := true
	for depth < 70 {
		code, r, _ := o.apply(path, "", put("tenant", "d", map[string]any{"description": "x"}))
		if code != 200 {
			say("tenant at depth %d (under %d levels): HTTP %d %s", depth+2, depth+1, code, firstLine(r.Error, r.codes()))
			deepOK = false
			break
		}
		path += "/d"
		depth++
	}
	if deepOK {
		say("made tenants nested to depth %d (root/lm/d/...)", depth+1)
	}
	if f := failed(); f != 0 {
		broke(&ok, "nested tenants: failed_entries %v", f)
	}
	try("a workload in the deepest tenant", path, wl("deepwl"))
	try("a kind deepkind in the deepest tenant", path, put("kind", "deepkind", kindDef(fnote("a"))))
	try("then kind deepkind in root/lm, far above it", "lm", put("kind", "deepkind", kindDef(fnote("a"))))
	try("then kind deepkind in root", "root", put("kind", "deepkind", kindDef(fnote("a"))))
	try("a kind unrelated in root/lm (deepkind's tenants walked)", "lm", put("kind", "unrelated", kindDef(fnote("a"))))
	_, gc := o.get(path, "workload", "deepwl")
	say("    GET the deepest tenant's workload: HTTP %d", gc)

	// L3: big and deep JSON.
	try("a workload with a 2 MiB command string", "lm", put("workload", "big2m", map[string]any{"image": "i", "command": []string{strings.Repeat("y", 2<<20)}}))
	cmd := make([]string, 100000)
	for i := range cmd {
		cmd[i] = "z"
	}
	try("a workload with a command list of 100,000 strings", "lm", put("workload", "list100k", map[string]any{"image": "i", "command": cmd}))
	env := map[string]any{}
	for i := 0; i < 50000; i++ {
		env[fmt.Sprintf("K%d", i)] = "v"
	}
	try("a workload with an env map of 50,000 keys", "lm", put("workload", "map50k", map[string]any{"image": "i", "env": env}))
	{
		deep := strings.Repeat("[", 20000) + strings.Repeat("]", 20000)
		body := `{"tenant":"root/lm","changeset":{"changes":[{"op":"put","kind":"workload","name":"deepjson","fields":{"image":"i","command":` + deep + `}}]}}`
		code, b := rawPost(o, "/v1/apply", []byte(body))
		say("%-74s -> HTTP %d %s", "a body with a value nested 20,000 deep", code, firstLine(string(b), ""))
		deep = strings.Repeat("[", 9000) + strings.Repeat("]", 9000)
		body = `{"tenant":"root/lm","changeset":{"changes":[{"op":"put","kind":"workload","name":"deepjson","fields":{"image":"i","nosuch":` + deep + `}}]}}`
		code, b = rawPost(o, "/v1/apply", []byte(body))
		say("%-74s -> HTTP %d %s", "an unknown field whose value is nested 9,000 deep", code, firstLine(string(b), ""))
	}

	// L4: many reference fields.
	var refs []map[string]any
	vals := map[string]any{}
	for i := 0; i < 1000; i++ {
		refs = append(refs, map[string]any{"name": fmt.Sprintf("r%d", i), "type": map[string]any{"base": "ref", "ref": "workload"}, "effect": "live"})
		vals[fmt.Sprintf("r%d", i)] = "api"
	}
	o.must("lm", wl("api"))
	try("a kind of 1,000 reference fields", "lm", put("kind", "refs1000", kindDef(refs...)))
	try("  an object of it with all 1,000 set to api", "lm", put("refs1000", "all", vals))
	var lrefs []map[string]any
	lvals := map[string]any{}
	for i := 0; i < 100; i++ {
		lrefs = append(lrefs, map[string]any{"name": fmt.Sprintf("l%d", i), "type": map[string]any{"base": "list", "elem": map[string]any{"base": "ref", "ref": "workload"}}, "effect": "live"})
		l := make([]string, 99)
		for j := range l {
			l[j] = "api"
		}
		lvals[fmt.Sprintf("l%d", i)] = l
	}
	try("a kind of 100 list-of-reference fields", "lm", put("kind", "lrefs", kindDef(lrefs...)))
	try("  an object with 100 x 99 = 9,900 references to api", "lm", put("lrefs", "many", lvals))
	var ix []map[string]any
	for i := 0; i < 1000; i++ {
		ix = append(ix, map[string]any{"name": fmt.Sprintf("i%d", i), "type": map[string]any{"base": "int"}, "indexed": true, "effect": "live"})
	}
	try("a kind of 1,000 indexed fields", "lm", put("kind", "idx1000", kindDef(ix...)))
	var ix20 []map[string]any
	for i := 0; i < 20; i++ {
		ix20 = append(ix20, map[string]any{"name": fmt.Sprintf("i%d", i), "type": map[string]any{"base": "int"}, "indexed": true, "effect": "live"})
	}
	try("a kind of 20 indexed fields", "lm", put("kind", "idx20", kindDef(ix20...)))
	code, _ := try("a workload deleting api while 'all' and 'many' refer to it", "lm", del("workload", "api"))
	_ = code

	// L5: extreme integers and quantities.
	ints := []map[string]any{{"name": "n", "type": map[string]any{"base": "int"}, "effect": "live"},
		{"name": "q", "type": map[string]any{"base": "quantity", "unit": "bytes"}, "effect": "live"},
		{"name": "d", "type": map[string]any{"base": "quantity", "unit": "duration"}, "effect": "live"}}
	try("a kind with an int, a byte quantity and a duration", "lm", put("kind", "nums", kindDef(ints...)))
	for _, c := range []struct {
		name string
		v    map[string]any
	}{
		{"n = 9223372036854775807", map[string]any{"n": json.Number("9223372036854775807")}},
		{"n = -9223372036854775808", map[string]any{"n": json.Number("-9223372036854775808")}},
		{"n = 9223372036854775808", map[string]any{"n": json.Number("9223372036854775808")}},
		{"n = 1e3", map[string]any{"n": json.Number("1e3")}},
		{"n = -0", map[string]any{"n": json.Number("-0")}},
		{"q = 9223372036854775807", map[string]any{"q": json.Number("9223372036854775807")}},
		{"q = \"8388607Ti\"", map[string]any{"q": "8388607Ti"}},
		{"q = \"8388608Ti\" (2^63 bytes)", map[string]any{"q": "8388608Ti"}},
		{"q = \"99999999999999999999\"", map[string]any{"q": "99999999999999999999"}},
		{"d = \"2562047h\"", map[string]any{"d": "2562047h"}},
		{"d = \"2562048h\"", map[string]any{"d": "2562048h"}},
		{"d = \"-1s\"", map[string]any{"d": "-1s"}},
		{"d = \"1ns\"", map[string]any{"d": "1ns"}},
	} {
		code, _ := try("nums "+c.name, "lm", put("nums", "x", c.v))
		if code == 200 {
			x, _ := o.get("lm", "nums", "x")
			say("    reads back n=%s q=%s d=%s", field(x, "n"), field(x, "q"), field(x, "d"))
		}
	}
	mm := []map[string]any{{"name": "n", "type": map[string]any{"base": "int", "min": json.Number("-9223372036854775808"), "max": json.Number("9223372036854775807")}, "effect": "live"}}
	try("a kind whose int has min -2^63 and max 2^63-1", "lm", put("kind", "mm", kindDef(mm...)))
	mm[0]["type"].(map[string]any)["max"] = json.Number("9223372036854775808")
	try("a kind whose int has max 2^63", "lm", put("kind", "mm2", kindDef(mm...)))

	// L6: text with NUL, invalid UTF-8 and lone surrogates.
	try("a kind with a free string field", "lm", put("kind", "txt", kindDef(map[string]any{"name": "s", "type": map[string]any{"base": "string"}, "effect": "live"})))
	try("txt nul: a string of NULs and text", "lm", put("txt", "nul", map[string]any{"s": "a\x00b\x00\x00c"}))
	if x, _ := o.get("lm", "txt", "nul"); true {
		say("    reads back %s", field(x, "s"))
		if field(x, "s") != `"a\u0000b\u0000\u0000c"` {
			broke(&ok, "a string with NULs read back as %s", field(x, "s"))
		}
	}
	for _, c := range []struct{ name, raw string }{
		{"invalid UTF-8 bytes", "a\xff\xfeb"},
		{"a lone surrogate escape", `a\ud800b`},
		{"an overlong encoding", "a\xc0\xafb"},
	} {
		body := `{"tenant":"root/lm","request_id":"%s","changeset":{"changes":[{"op":"put","kind":"txt","name":"bad","fields":{"s":"` + c.raw + `"}}]}}`
		rid := newID()
		b1 := []byte(fmt.Sprintf(body, rid))
		f0 := failed()
		code, b := rawPost(o, "/v1/apply", b1)
		x, _ := o.get("lm", "txt", "bad")
		code2, b2 := rawPost(o, "/v1/apply", b1)
		say("%-74s -> HTTP %d %s; reads back %s; the same request again: HTTP %d replayed %v", "txt bad: "+c.name, code, firstLine(string(b), ""), field(x, "s"), code2, bytes.Contains(b2, []byte(`"replayed":true`)))
		if f := failed(); f != f0 {
			broke(&ok, "%s: failed_entries went from %v to %v", c.name, f0, f)
		}
	}

	// L7: at the 8 MiB cap. Find the longest command string that commits, then commit three of
	// that size in a row, restart, and read them back.
	lo, hi := 1<<20, 8<<20
	for hi-lo > 4096 {
		mid := (lo + hi) / 2
		code, r, _ := o.apply("lm", "", put("workload", fmt.Sprintf("probe%d", mid), map[string]any{"image": "i", "command": []string{strings.Repeat("p", mid)}}))
		if code == 200 {
			lo = mid
		} else {
			if hi-lo > 1<<20 || (r.codes() != "P0603" && code != 400 && code != 413) {
				say("    probe %d: HTTP %d %s", mid, code, r.short())
			}
			hi = mid
		}
	}
	say("the longest command string that commits: about %d bytes (between %d and %d)", lo, lo, hi)
	for i := 0; i < 3; i++ {
		try(fmt.Sprintf("cap%d: a workload with a %d-byte command string", i, lo), "lm", put("workload", fmt.Sprintf("cap%d", i), map[string]any{"image": "i", "command": []string{strings.Repeat(string(rune('a'+i)), lo)}}))
	}
	try("an update of cap0 to another string of the same length", "lm", put("workload", "cap0", map[string]any{"image": "i", "command": []string{strings.Repeat("z", lo)}}))
	try("an update of cap1 to a string half that length", "lm", put("workload", "cap1", map[string]any{"image": "i", "command": []string{strings.Repeat("z", lo/2)}}))
	try("an update of cap2 to a 10-byte string", "lm", put("workload", "cap2", map[string]any{"image": "i", "command": []string{"short-text"}}))
	try("an update of cap2's image only", "lm", put("workload", "cap2", map[string]any{"image": "j", "command": []string{strings.Repeat("c", lo)}}))
	try("a delete of cap2", "lm", del("workload", "cap2"))
	try("a workload whose command is '<' times 1.3 M (6 bytes each once escaped)", "lm", put("workload", "lt", map[string]any{"image": "i", "command": []string{strings.Repeat("<", 1300000)}}))
	// 1,000 changes, each near an even share of the cap.
	var many []chg
	per := 7600
	for i := 0; i < 1000; i++ {
		many = append(many, put("workload", fmt.Sprintf("m%d", i), map[string]any{"image": "i", "command": []string{strings.Repeat("m", per)}}))
	}
	for {
		code, r := try(fmt.Sprintf("1,000 workloads with a %d-byte command each", per), "lm", many...)
		if code == 200 || (r.codes() != "P0603" && !strings.Contains(r.Error, "entry cap")) || per < 1000 {
			break
		}
		per -= 200
		for i := range many {
			many[i].Fields["command"] = []string{strings.Repeat("m", per)}
		}
	}
	// A restart replays or reads it all back.
	s.kill9()
	s.start()
	o = s.as(tok["owner"])
	for i := 0; i < 2; i++ { // cap2 was deleted above
		x, code := o.get("lm", "workload", fmt.Sprintf("cap%d", i))
		got := len(field(x, "command"))
		say("after kill -9 and a restart, cap%d: HTTP %d, command field %d bytes of JSON", i, code, got)
		if code != 200 || got < lo {
			broke(&ok, "cap%d did not read back after a restart", i)
		}
	}
	x, code2 := o.get("lm", "workload", "m999")
	say("after the restart, m999: HTTP %d, command field %d bytes of JSON", code2, len(field(x, "command")))
	invariants(&ok, o, "after the limit inputs")
	return ok
}

func rawPost(c *client, path string, body []byte) (int, []byte) {
	req, _ := http.NewRequest("POST", c.s.base+path, bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+c.tok)
	req.Header.Set("Content-Type", "application/json")
	h := &http.Client{Timeout: 60 * time.Second}
	resp, err := h.Do(req)
	if err != nil {
		return 0, []byte(err.Error())
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, b
}
