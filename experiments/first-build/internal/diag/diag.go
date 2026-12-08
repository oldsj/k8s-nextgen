// Package diag renders diagnoses and keeps each workload's damping bucket.
//
// A diagnosis is stored as its code and its facts, as text. Its message is rendered when read
// (plans/stage2.md, "Declared on the kind"): the first line from stored facts only, so it does
// not change while the diagnosis is open; later lines and the help from the same facts, each
// dropped when a fact it names is missing.
package diag

import (
	"encoding/json"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// Rendered is one diagnosis as text.
type Rendered struct {
	Code  string   `json:"code"`
	Title string   `json:"title"`
	First string   `json:"first"` // "web has run 1.2 s and is not ready; it calls api, which is not ready"
	More  []string `json:"more,omitempty"`
	Help  string   `json:"help,omitempty"`
}

// Line is the first line with its code: "error[R0107] web has run ...".
func (r Rendered) Line() string { return "error[" + r.Code + "] " + r.First }

// Render renders a diagnosis from its declaration and stored facts.
func Render(d kinds.DiagnosisDecl, facts map[string]string) Rendered {
	types := map[string]kinds.Type{}
	for _, f := range d.Facts {
		types[f.Name] = f.Type
	}
	lines := strings.Split(d.Message, "\n")
	out := Rendered{Code: d.Code, Title: d.Title}
	for i, l := range lines {
		s, ok := fill(l, facts, types)
		switch {
		case i == 0:
			out.First = s
		case ok:
			out.More = append(out.More, s)
		}
	}
	if h, ok := fill(d.Help, facts, types); ok {
		out.Help = h
	}
	return out
}

// fill replaces each {fact}. ok is false when a named fact is missing or empty.
func fill(s string, facts map[string]string, types map[string]kinds.Type) (string, bool) {
	var b strings.Builder
	ok := true
	for {
		i := strings.IndexByte(s, '{')
		if i < 0 {
			b.WriteString(s)
			return b.String(), ok
		}
		j := strings.IndexByte(s[i:], '}')
		if j < 0 {
			b.WriteString(s)
			return b.String(), ok
		}
		name := s[i+1 : i+j]
		b.WriteString(s[:i])
		v, has := facts[name]
		if !has || v == "" || v == "[]" {
			ok = false
			b.WriteString("?")
		} else {
			b.WriteString(Value(types[name], v))
		}
		s = s[i+j+1:]
	}
}

// Value renders one stored fact by its type: durations in seconds, bytes in binary units,
// lists joined with commas.
func Value(t kinds.Type, v string) string {
	switch {
	case t.Base == "quantity" && t.Unit == "duration":
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil {
			return v
		}
		return Seconds(n)
	case t.Base == "quantity" && t.Unit == "bytes":
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil {
			return v
		}
		return Bytes(n)
	case t.Base == "list":
		var xs []string
		if json.Unmarshal([]byte(v), &xs) == nil {
			return strings.Join(xs, ", ")
		}
	}
	return v
}

// Seconds renders milliseconds as seconds to a tenth: "1.2 s", "1 s".
func Seconds(ms int64) string {
	return strconv.FormatFloat(float64((ms+50)/100)/10, 'f', -1, 64) + " s"
}

// Bytes renders a byte count in the largest binary unit that divides it.
func Bytes(n int64) string {
	for _, u := range []struct {
		s string
		n int64
	}{{"GiB", 1 << 30}, {"MiB", 1 << 20}, {"KiB", 1 << 10}} {
		if n >= u.n && n%u.n == 0 {
			return strconv.FormatInt(n/u.n, 10) + " " + u.s
		}
	}
	return strconv.FormatInt(n, 10) + " B"
}
