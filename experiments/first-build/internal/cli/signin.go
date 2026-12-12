package cli

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// SignInUsage is the built-in sign-in's commands' usage (plans/first-fifteen-minutes.md,
// slice 7).
const SignInUsage = `sign-in admit CODE [--yes]
sign-in list [--all] [--json]
sign-in end ID`

// SignIn is `nextgen sign-in`: admit the browser that shows CODE as the person whose token
// this is, list sign-ins, or end one. Admit says who is admitted, until when and on which
// gateways, and asks for a yes; --yes is for scripts. A refused admit writes nothing.
func SignIn(args []string) int {
	if len(args) == 0 {
		return usageErr("sign-in", "usage:\n"+SignInUsage)
	}
	verb := args[0]
	fs := flag.NewFlagSet("sign-in", flag.ContinueOnError)
	yes := fs.Bool("yes", false, "admit: do not ask")
	all := fs.Bool("all", false, "list: every person's sign-ins, not only your own")
	asJSON := fs.Bool("json", false, "list: print JSON")
	life := fs.Duration("test-lifetime", 0, "admit: a shorter lifetime, which a server takes under its test hooks only")
	cf := connFlags(fs)
	pos, err := Parse(fs, args[1:])
	if err != nil {
		return usageErr("sign-in", "usage:\n"+SignInUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	switch verb {
	case "admit":
		if len(pos) != 1 {
			return usageErr("sign-in", "usage: sign-in admit CODE [--yes]")
		}
		req := admission.SignInAdmit{Code: pos[0], Dry: true, LifetimeMs: life.Milliseconds()}
		dry, err := c.SignInAdmit(cx, req)
		if err != nil {
			return fail(err)
		}
		fmt.Fprintf(Out, "admit the browser that shows this code as %s, until %s, on %s\n", dry.Person, dry.Ends, gatewaysOf(dry))
		if dry.Deleted > 0 {
			fmt.Fprintf(Out, "  and delete %d of your sign-ins that have ended\n", dry.Deleted)
		}
		if !*yes {
			fmt.Fprint(Out, "admit? [y/N] ")
			line, _ := bufio.NewReader(Stdin).ReadString('\n')
			if a := strings.ToLower(strings.TrimSpace(line)); a != "y" && a != "yes" {
				fmt.Fprintln(Out, "not admitted; nothing was written (--yes admits without asking)")
				return ExitError
			}
		}
		req.Dry = false
		out, err := c.SignInAdmit(cx, req)
		if err != nil {
			return fail(err)
		}
		fmt.Fprintf(Out, "admitted: sign-in %s (%s) for %s, until %s, on %s; %d live\n", out.Name, out.ID, out.Person, out.Ends, gatewaysOf(out), out.Live)
		fmt.Fprintf(Out, "  `nextgen sign-in end %s` ends it sooner\n", out.ID)
		return ExitOK
	case "list":
		if len(pos) != 0 {
			return usageErr("sign-in", "usage: sign-in list [--all] [--json]")
		}
		ss, err := c.SignInList(cx, *all)
		if err != nil {
			return fail(err)
		}
		if *asJSON {
			b, _ := json.MarshalIndent(ss, "", "  ")
			fmt.Fprintln(Out, string(b))
			return ExitOK
		}
		if len(ss) == 0 {
			fmt.Fprintln(Out, "no sign-ins")
		}
		now := time.Now()
		for _, s := range ss {
			state := "live, ends " + s.Ends
			if !s.Live {
				state = "ended " + s.Ends
			} else if e, err := time.Parse(time.RFC3339, s.Ends); err == nil {
				state += fmt.Sprintf(" (in %s)", e.Sub(now).Truncate(time.Second))
			}
			fmt.Fprintf(Out, "%s  %s  %s  made %s  %s\n", s.ID, s.Name, s.Person, s.Made, state)
		}
		return ExitOK
	case "end":
		if len(pos) != 1 {
			return usageErr("sign-in", "usage: sign-in end ID")
		}
		id, err := ident.Parse(pos[0])
		if err != nil {
			return usageErr("sign-in", "ID is a sign-in's identity, as `nextgen sign-in list` shows it")
		}
		res, err := c.SignInEnd(cx, id)
		if err != nil {
			return fail(err)
		}
		fmt.Fprintf(Out, "ended: sign-in %s at index %d\n", id, res.Index.I)
		return ExitOK
	}
	return usageErr("sign-in", "usage:\n"+SignInUsage)
}

func gatewaysOf(a admission.SignInAdmitted) string {
	if len(a.Gateways) == 0 {
		return "no gateway (" + a.NoGateway + ")"
	}
	return "gateway " + strings.Join(a.Gateways, ", ")
}
