package cli

// Round 3: diagnoses rendered in the design's message format, from typed facts only.
// Every line comes from a field the control plane recorded or the node reported.

import (
	"fmt"
	"os"
	"strings"
)

type diagFacts struct {
	ExitCode         *int     `json:"exit_code"`
	RunSeconds       float64  `json:"run_seconds"`
	LastOutput       []string `json:"last_output"`
	NodeName         string   `json:"node_name"`
	Error            string   `json:"error"`
	Image            string   `json:"image"`
	Attempt          int      `json:"attempt"`
	Ports            []int    `json:"ports"`
	WaitedS          float64  `json:"waited_s"`
	ReadyWithin      int      `json:"ready_within_s"`
	Reason           string   `json:"reason"`
	Listening        []int    `json:"listening"`
	Processes        []string `json:"processes"`
	Address          string   `json:"address"`
	Address6         string   `json:"address6"`
	IPv4Only         []int    `json:"ipv4_only"`
	LimitBytes       int64    `json:"limit_bytes"`
	PeakBytes        int64    `json:"peak_bytes"`
	Killed           string   `json:"killed"`
	OOMKills         int      `json:"oom_kills"`
	CauseWorkload    string   `json:"cause_workload"`
	CauseCode        string   `json:"cause_code"`
	CauseState       string   `json:"cause_state"`
}

type diagnosis struct {
	ID               string    `json:"id"`
	Code             string    `json:"code"`
	Title            string    `json:"title"`
	InstanceID       string    `json:"instance_id"`
	Generation       int       `json:"generation"`
	WorkloadRevision int       `json:"workload_revision"`
	StartedAt        string    `json:"started_at"`
	EndedAt          string    `json:"ended_at"`
	EndReason        string    `json:"end_reason"`
	Facts            diagFacts `json:"facts"`
	Workload         string    `json:"workload"`
	Open             bool      `json:"open"`
	TimesInARow      int       `json:"times_in_a_row"`
	NextRetryS       *float64  `json:"next_retry_s"`
	CurrentGen       int       `json:"current_generation"`
	Cause            *diagnosis `json:"cause"`
	CauseNote        string    `json:"cause_note"`
}

func mib(b int64) string { return fmt.Sprintf("%.1f MiB", float64(b)/(1<<20)) }

func ints(xs []int) string {
	var s []string
	for _, x := range xs {
		s = append(s, fmt.Sprint(x))
	}
	return strings.Join(s, ", ")
}

func shortID(s string) string {
	if len(s) > 12 {
		return s[:12]
	}
	return s
}

// srcLine finds the line of a changeset file that declares a name, the way a
// compiler points at a source line. Only apply knows the file.
func srcLine(file, name string) string {
	if file == "" {
		return ""
	}
	b, err := os.ReadFile(file)
	if err != nil {
		return ""
	}
	for i, l := range strings.Split(string(b), "\n") {
		if strings.Contains(l, `"name": "`+name+`"`) {
			l = strings.TrimSpace(l)
			if len(l) > 60 {
				l = l[:60] + " ..."
			}
			return fmt.Sprintf("%s:%d   %s", file, i+1, l)
		}
	}
	return ""
}

func inARow(d *diagnosis) string {
	if d.TimesInARow > 1 {
		return fmt.Sprintf(", %d times in a row", d.TimesInARow)
	}
	return ""
}

// renderDiag returns the body lines of a diagnosis (after the error[...] line).
func renderDiag(d *diagnosis, ind string) []string {
	var out []string
	p := func(f string, a ...any) { out = append(out, ind+fmt.Sprintf(f, a...)) }
	f := d.Facts
	gen := fmt.Sprintf("generation %d", d.Generation)
	if d.Open && d.CurrentGen > d.Generation {
		gen = fmt.Sprintf("generation %d (now %d)", d.Generation, d.CurrentGen)
	}
	where := fmt.Sprintf("instance %s %s on node %s", shortID(d.InstanceID), gen, f.NodeName)
	if f.Address6 != "" {
		where += fmt.Sprintf(" (%s, %s)", f.Address6, f.Address)
	} else if f.Address != "" {
		where += fmt.Sprintf(" (%s)", f.Address)
	}
	output := func() {
		if len(f.LastOutput) > 0 {
			p("last output:")
			lo := f.LastOutput
			if len(lo) > 5 {
				lo = lo[len(lo)-5:]
			}
			for _, l := range lo {
				p("    %s", l)
			}
		}
	}
	switch d.Code {
	case "R0101":
		p("%s: image %s cannot be pulled%s", where, f.Image, inARow(d))
		p("the node said:")
		p("    %s", strings.TrimSpace(lastLine(f.Error)))
		p("help: check the image's name and tag; the node could not read its manifest")
	case "R0102", "R0103", "R0104":
		code := "?"
		if f.ExitCode != nil {
			code = fmt.Sprint(*f.ExitCode)
		}
		p("%s exited with code %s after %.1f s%s", where, code, f.RunSeconds, inARow(d))
		output()
	case "R0105":
		p("%s has run %.0f s (ready_within_s is %d); port %s does not accept connections: %s", where, f.WaitedS, f.ReadyWithin, ints(f.Ports), f.Reason)
		if len(f.IPv4Only) > 0 {
			p("port %s accepts on IPv4 only; an instance is reached at its IPv6 address", ints(f.IPv4Only))
		}
		if len(f.Listening) > 0 {
			p("the instance listens on %s", ints(f.Listening))
		}
		for _, pr := range f.Processes {
			fs := strings.Fields(pr)
			if len(fs) > 0 && fs[0] == "UID" {
				continue // runsc ps header
			}
			if len(fs) >= 9 { // runsc ps: UID PID PPID PGID C TTY STIME TIME CMD
				pr = fmt.Sprintf("PID %s, CPU time %s: %s", fs[1], fs[7], strings.Join(fs[8:], " "))
			}
			p("process: %s", pr)
		}
		output()
		switch {
		case len(f.IPv4Only) > 0:
			p("help: make the process listen on [::]:%d (all addresses), not 0.0.0.0", f.IPv4Only[0])
		case len(f.Listening) > 0:
			p("help: the process listens on %s, not %s: declare port %s, or make it listen on %s", ints(f.Listening), ints(f.Ports), ints(f.Listening), ints(f.Ports))
		default:
			p("help: make the process listen on %s, or remove the port from the declaration", ints(f.Ports))
		}
	case "R0106":
		if f.ExitCode != nil {
			who := "its main process was killed for memory"
			if f.Killed != "" {
				who = "its main process (" + f.Killed + ") was killed for memory"
			}
			p("%s: %s, exit code %d after %.1f s%s", where, who, *f.ExitCode, f.RunSeconds, inARow(d))
		} else {
			who := "a process inside it"
			if f.Killed != "" {
				who += " (" + f.Killed + ")"
			}
			p("%s: %s was killed for memory; the main process still runs", where, who)
		}
		if f.OOMKills > 0 {
			p("kills for memory in this generation: %d", f.OOMKills)
		}
		p("memory limit %s (memory_mib %d), peak use %s", mib(f.LimitBytes), f.LimitBytes>>20, mib(f.PeakBytes))
		output()
		p("help: raise memory_mib above %d, or make the process use less; memory_mib is both what is reserved and the limit", f.LimitBytes>>20)
	case "R0107":
		p("%s has run %.0f s and is not ready: %s", where, f.WaitedS, f.Reason)
		if d.Open && d.Cause != nil {
			p("it calls %s, which is not ready:", d.Cause.Workload)
			p("caused by error[%s]: %s  (%s)", d.Cause.Code, d.Cause.Title, d.Cause.Workload)
			out = append(out, renderDiag(d.Cause, ind+"    ")...)
			if dp := deepest(d); dp != d.Cause {
				p("deepest known cause: error[%s] in %s", dp.Code, dp.Workload)
			}
		} else if d.CauseNote != "" {
			p("it calls %s: %s", f.CauseWorkload, d.CauseNote)
		} else {
			p("it calls %s, which was not ready (%s) when this opened", f.CauseWorkload, firstNonEmpty(f.CauseCode, f.CauseState))
		}
		output()
		p("help: fix %s first; %s is not restarted for this, so if it keeps retrying %s it becomes ready with no change to %s", f.CauseWorkload, d.Workload, f.CauseWorkload, d.Workload)
	}
	if d.Open && d.NextRetryS != nil {
		if *d.NextRetryS < 0 {
			p("restarted: a new generation is starting")
		} else {
			p("next retry in %.0f s", *d.NextRetryS)
		}
	}
	if !d.Open {
		p("ended %s: %s", shortT(d.EndedAt), d.EndReason)
	}
	return out
}

func deepest(d *diagnosis) *diagnosis {
	for d != nil && d.Cause != nil {
		d = d.Cause
	}
	return d
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func printDiagnosis(csID, name string, d *diagnosis, src string) {
	fmt.Printf("\nx %s did not become ready (changeset %s)\n\n", name, csID)
	fmt.Printf("error[%s]: %s\n", d.Code, d.Title)
	if src != "" {
		fmt.Printf("  --> %s\n", src)
	}
	for _, l := range renderDiag(d, "  ") {
		fmt.Println(l)
	}
	fmt.Printf("  more: tb explain workload %s\n", name)
}
