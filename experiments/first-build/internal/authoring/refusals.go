package authoring

import (
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// The tool's own refusals, the T family (plans/stage5.md, decision 6). They are declared here
// in the form a kind declares a diagnosis and rendered by diag.Render. They are not in the
// seed and are never stored: nothing reached the server. Slice 1 uses T0101 to T0105, T0201
// and T0203; T0202 and T0204 to T0206 are reserved for slice 4.
var decls = []kinds.DiagnosisDecl{
	{Code: "T0101", Title: "the source file does not parse",
		Facts:   []kinds.FactDecl{fact("problem")},
		Message: "the source file does not parse: {problem}",
		Help:    "fix the file at the position shown"},
	{Code: "T0102", Title: "an import the source file may not make",
		Facts:   []kinds.FactDecl{fact("import"), fact("why")},
		Message: "the source file may not import {import}: {why}",
		Help:    "a source file imports only .ts and .json files inside its own folder, by relative path; there are no packages and no host modules"},
	{Code: "T0103", Title: "the source file threw while it ran",
		Facts:   []kinds.FactDecl{fact("error")},
		Message: "the source file threw while it ran: {error}",
		Help:    "a source file has no clock, randomness, environment, network, timers or code built from strings, and every name it uses must be declared"},
	{Code: "T0104", Title: "an object declared twice",
		Facts:   []kinds.FactDecl{fact("kind"), fact("name"), fact("first")},
		Message: "{kind} {name} is declared twice\nfirst declared at {first}",
		Help:    "keep one declaration, or change the first from a layer with override()"},
	{Code: "T0105", Title: "a reference written as a bare name, or with a handle of another kind",
		Facts:   []kinds.FactDecl{fact("field"), fact("problem")},
		Message: "{problem}",
		Help:    "write the handle the declaring call returned, or ref(KIND, NAME) for an object this file does not declare"},
	{Code: "T0201", Title: "stopped: it ran longer than its time limit",
		Facts:   []kinds.FactDecl{fact("stage"), {Name: "limit", Type: kinds.Type{Base: "quantity", Unit: "duration"}, Required: true}, fact("enforced")},
		Message: "evaluation stopped: it ran longer than its time limit of {limit}\nstage {stage}, enforced by {enforced}",
		Help:    "a source file that loops for ever never finishes; look at the loop that was running"},
	{Code: "T0203", Title: "stopped: its calls went deeper than the limit",
		Facts:   []kinds.FactDecl{fact("stage"), {Name: "limit", Type: kinds.Type{Base: "int"}, Required: true}, fact("enforced")},
		Message: "evaluation stopped: its calls went deeper than the limit of {limit}\nstage {stage}, enforced by {enforced}",
		Help:    "a function that calls itself with no end recurses for ever; look at the call that was running"},
}

func fact(name string) kinds.FactDecl {
	return kinds.FactDecl{Name: name, Type: kinds.Type{Base: "string"}, Required: true}
}

// Decls are the tool's refusal declarations, for anyone who prints or lists them.
func Decls() []kinds.DiagnosisDecl { return decls }

// Position is where in a source file something was written: the file as typed on the command
// line, or the entry's folder joined with an import's relative path; the line; and a column,
// which points inside the call or at the token (the engine's choice).
type Position struct {
	File   string `json:"file"`
	Line   int    `json:"line"`
	Column int    `json:"column"`
}

func (p Position) String() string {
	if p.File == "" {
		return ""
	}
	// The file's name is the person's, or an import's: made printable as any text from a file.
	if p.Column > 0 {
		return fmt.Sprintf("%s:%d:%d", printable(p.File), p.Line, p.Column)
	}
	return fmt.Sprintf("%s:%d", printable(p.File), p.Line)
}

// Refusal is one thing the tool refuses before a plan, as data. Its JSON form is what
// `nextgen evaluate --json` prints.
type Refusal struct {
	Code    string            `json:"code"`
	Message string            `json:"message"`
	Object  string            `json:"object,omitempty"`
	Kind    string            `json:"kind,omitempty"`
	Field   string            `json:"field,omitempty"`
	File    string            `json:"file,omitempty"`
	Line    int               `json:"line,omitempty"`
	Column  int               `json:"column,omitempty"`
	Facts   map[string]string `json:"facts,omitempty"`
	More    []string          `json:"more,omitempty"`
	Help    string            `json:"help,omitempty"`
}

// refuse renders a refusal from its declaration and facts. A fact can hold text the source
// file wrote, such as a thrown message or an object's name, so each is made printable first:
// a control character reaches the terminal as an escape, never as itself.
func refuse(code string, facts map[string]string, at Position) Refusal {
	for k, v := range facts {
		facts[k] = printable(v)
	}
	for _, d := range decls {
		if d.Code == code {
			r := diag.Render(d, facts)
			return Refusal{Code: code, Message: r.First, More: r.More, Help: r.Help, Facts: facts,
				File: at.File, Line: at.Line, Column: at.Column}
		}
	}
	panic("authoring: no refusal declared as " + code)
}

// printable writes each control character but a tab as an escape: \x1b for one below 0x80,
// \u009b for one in the C1 range, so text from a source file cannot move the cursor, change
// a window's title or forge a line of the refusal.
// A byte that is not part of a character in UTF-8, such as a lone 0x9b, is written as \x9b.
func printable(s string) string {
	if utf8.ValidString(s) && !strings.ContainsFunc(s, control) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); {
		r, n := utf8.DecodeRuneInString(s[i:])
		switch {
		case r == utf8.RuneError && n == 1:
			fmt.Fprintf(&b, `\x%02x`, s[i])
		case !control(r):
			b.WriteString(s[i : i+n])
		case r < 0x80:
			fmt.Fprintf(&b, `\x%02x`, r)
		default:
			fmt.Fprintf(&b, `\u%04x`, r)
		}
		i += n
	}
	return b.String()
}

// Printable is printable for each line of a text of several lines, such as a server's
// rejection, which may quote a name from a source file: its line breaks stay.
func Printable(s string) string {
	ls := strings.Split(s, "\n")
	for i, l := range ls {
		ls[i] = printable(l)
	}
	return strings.Join(ls, "\n")
}

// PrintableLine is printable for text that must stay on one line, such as a stored path: a
// line break in it is written as an escape too.
func PrintableLine(s string) string { return printable(s) }

func control(r rune) bool { return r != '\t' && (r < 0x20 || (r >= 0x7f && r < 0xa0)) }

// At is the refusal's position.
func (r Refusal) At() Position { return Position{File: r.File, Line: r.Line, Column: r.Column} }

// Text renders a refusal as a person reads it:
//
//	error[T0104] api: workload api is declared twice
//	  --> examples/stage5/declared-twice.ts:5:9   workload("api", {
//	  first declared at examples/stage5/demo.ts:13:28
//	  help: keep one declaration, or change the first from a layer with override()
func (r Refusal) Text() string {
	var b strings.Builder
	at := r.Object
	if r.Field != "" {
		if at != "" {
			at += "."
		}
		at += r.Field
	}
	if at != "" {
		fmt.Fprintf(&b, "error[%s] %s: %s", r.Code, printable(at), r.Message)
	} else {
		fmt.Fprintf(&b, "error[%s] %s", r.Code, r.Message)
	}
	if l := PointerLine(r.At()); l != "" {
		b.WriteString("\n" + l)
	}
	for _, m := range r.More {
		b.WriteString("\n  " + m)
	}
	if r.Help != "" {
		b.WriteString("\n  help: " + r.Help)
	}
	return b.String()
}

// PointerLine is the "  --> FILE:LINE:COL   TEXT" line for a position, or "" for none. The
// text is the line as the file holds it now, trimmed and cut at 120 bytes, and left out when
// the file cannot be read.
func PointerLine(p Position) string {
	if p.File == "" {
		return ""
	}
	l := "  --> " + p.String()
	if t := lineText(p.File, p.Line); t != "" {
		l += "   " + t
	}
	return l
}

var fileCache = map[string][]byte{}

func lineText(path string, n int) string {
	b, ok := fileCache[path]
	if !ok {
		b, _ = os.ReadFile(path)
		fileCache[path] = b
	}
	t, ok := SourceLine(b, n)
	if !ok {
		return ""
	}
	return ShownLine(t)
}

// SourceLine is line n of a file's bytes, counted from 1 as the engine and an editor count
// lines, with the spaces around it trimmed; false when the file has no such line.
func SourceLine(b []byte, n int) (string, bool) {
	lines := lineBreak.Split(string(b), -1)
	if n < 1 || n > len(lines) {
		return "", false
	}
	return strings.TrimSpace(lines[n-1]), true
}

// ShownLine is a line of a file as a terminal is given it: cut at 120 bytes, before a
// character and never inside one, and made printable.
func ShownLine(t string) string {
	if len(t) > 120 {
		i := 120
		for i > 0 && !utf8.RuneStart(t[i]) {
			i--
		}
		t = t[:i]
	}
	return printable(t)
}

// lineBreak ends a line as the engine and an editor end one: a bare carriage return too.
var lineBreak = regexp.MustCompile("\r\n|\r|\n")

// lineFrom is the text of p's line from p's column on.
func lineFrom(p Position) string {
	if p.File == "" {
		return ""
	}
	lineText(p.File, p.Line) // fills the cache
	lines := lineBreak.Split(string(fileCache[p.File]), -1)
	if p.Line < 1 || p.Line > len(lines) {
		return ""
	}
	l := lines[p.Line-1]
	if p.Column < 1 || p.Column > len(l) {
		return ""
	}
	return l[p.Column-1:]
}
