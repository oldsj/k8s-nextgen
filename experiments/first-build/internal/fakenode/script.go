// Package fakenode is the fake node: it plays the node agent's part from a script. It shares
// only the protocol's schema with the control plane: it imports nodeproto, timing, ident and
// rev, and nothing of store, admission, session, evidence, controllers or view.
//
// An execution's state is a pure function of its behaviour, its start time and its control
// events, evaluated at the current wall time. So a fake node restarted on the same state
// directory adopts every instance with the state it would have reached.
package fakenode

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Behaviour is what one workload's instances do, from the script.
type Behaviour struct {
	Text     string        // as written: "flap:400ms/400ms+die:200ms"
	Kind     string        // ok | fail | nostart | volmissing | exit | listen | listen4 | oom | childoom | needenv | waitfor | late | flap | crashready | print | bulk
	Code     int           // exit:N
	Port     int           // listen:P, listen4:P
	MiB      int64         // oom:M, bulk:M
	Var      string        // needenv:V
	Workload string        // waitfor:W
	D        time.Duration // late:D, crashready:D, childoom:M (M in milliseconds), print:D
	A, B     time.Duration // flap:A/B
	Die      time.Duration // +die:D
	HasDie   bool
}

// Script maps a workload name to its behaviour. A workload not named behaves ok.
type Script map[string]Behaviour

// Of gives the behaviour for a workload.
func (s Script) Of(workload string) Behaviour {
	if b, ok := s[workload]; ok {
		return b
	}
	return Behaviour{Text: "ok", Kind: "ok"}
}

// Names lists the script's workloads in order.
func (s Script) Names() []string {
	var n []string
	for k := range s {
		n = append(n, k)
	}
	sort.Strings(n)
	return n
}

// ParseScript reads "workload=behaviour,..."; an empty script is valid.
func ParseScript(s string) (Script, error) {
	out := Script{}
	for _, item := range strings.Split(s, ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			continue
		}
		name, beh, ok := strings.Cut(item, "=")
		if !ok || name == "" {
			return nil, fmt.Errorf("script item %q is not workload=behaviour", item)
		}
		if _, dup := out[name]; dup {
			return nil, fmt.Errorf("script names workload %q twice", name)
		}
		b, err := ParseBehaviour(beh)
		if err != nil {
			return nil, fmt.Errorf("script item %q: %v", item, err)
		}
		out[name] = b
	}
	return out, nil
}

// ParseBehaviour reads one behaviour, with an optional "+die:D" modifier.
func ParseBehaviour(text string) (Behaviour, error) {
	b := Behaviour{Text: text}
	main, mod, hasMod := strings.Cut(text, "+")
	if hasMod {
		d, ok := strings.CutPrefix(mod, "die:")
		if !ok {
			return b, fmt.Errorf("modifier %q: the only modifier is die:D", mod)
		}
		dd, err := dur(d)
		if err != nil {
			return b, err
		}
		b.Die, b.HasDie = dd, true
	}
	kind, arg, hasArg := strings.Cut(main, ":")
	b.Kind = kind
	need := func() error {
		if !hasArg || arg == "" {
			return fmt.Errorf("behaviour %s needs an argument", kind)
		}
		return nil
	}
	var err error
	switch kind {
	case "ok", "fail", "nostart", "volmissing":
		if hasArg {
			return b, fmt.Errorf("behaviour %s takes no argument", kind)
		}
	case "exit":
		if err = need(); err == nil {
			b.Code, err = strconv.Atoi(arg)
		}
	case "listen", "listen4":
		if err = need(); err == nil {
			b.Port, err = strconv.Atoi(arg)
		}
	case "childoom":
		if err = need(); err == nil {
			var n int
			if n, err = strconv.Atoi(arg); err == nil && n <= 0 {
				err = fmt.Errorf("childoom's period must be above zero milliseconds")
			}
			b.D = time.Duration(n) * time.Millisecond
		}
	case "oom":
		if err = need(); err == nil {
			b.MiB, err = strconv.ParseInt(arg, 10, 64)
		}
	case "print":
		// Runs as ok, and its output has "line N" every D (fakenode/output.go).
		if err = need(); err == nil {
			if b.D, err = dur(arg); err == nil && b.D <= 0 {
				err = fmt.Errorf("print's period must be above zero")
			}
		}
	case "bulk":
		// Runs as ok, and its output has M MiB of lines from its start.
		if err = need(); err == nil {
			if b.MiB, err = strconv.ParseInt(arg, 10, 64); err == nil && (b.MiB <= 0 || b.MiB > 1024) {
				err = fmt.Errorf("bulk's size is 1 to 1024 MiB")
			}
		}
	case "needenv":
		err = need()
		b.Var = arg
	case "waitfor":
		err = need()
		b.Workload = arg
	case "late", "crashready":
		if err = need(); err == nil {
			b.D, err = dur(arg)
		}
	case "flap":
		if err = need(); err == nil {
			a, bb, ok := strings.Cut(arg, "/")
			if !ok {
				return b, fmt.Errorf("flap needs A/B, such as 400ms/400ms")
			}
			if b.A, err = dur(a); err == nil {
				b.B, err = dur(bb)
			}
			if err == nil && (b.A <= 0 || b.B <= 0) {
				err = fmt.Errorf("flap's phases must be above zero")
			}
		}
	default:
		return b, fmt.Errorf("no behaviour %q (ok, fail, nostart, volmissing, exit:N, listen:P, listen4:P, oom:M, childoom:M, needenv:V, waitfor:W, late:D, flap:A/B, crashready:D, print:D, bulk:M)", kind)
	}
	return b, err
}

func dur(s string) (time.Duration, error) {
	d, err := time.ParseDuration(s)
	if err != nil {
		return 0, err
	}
	if d < 0 {
		return 0, fmt.Errorf("duration %s is below zero", s)
	}
	return d, nil
}
