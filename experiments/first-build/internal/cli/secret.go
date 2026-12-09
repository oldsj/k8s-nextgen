package cli

import (
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// Stdin is where secret set reads the value.
var Stdin io.Reader = os.Stdin

// Secret is `secret set NAME --tenant T [--plan]`. It reads the value from stdin, every byte
// as given: a trailing newline is part of the value, so give it with printf, not echo. Nothing
// it prints holds the value. --plan shows what the set would do, with "value: changed" or
// "value: unchanged", and writes nothing; it exits 2 on rejections, like plan.
func Secret(args []string) int {
	if len(args) == 0 || args[0] != "set" {
		return usageErr("secret", "usage: secret set NAME --tenant T [--plan] < VALUE")
	}
	fs := flag.NewFlagSet("secret", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	planOnly := fs.Bool("plan", false, "show what the set would do, and write nothing")
	cf := connFlags(fs)
	pos, err := Parse(fs, args[1:])
	if err != nil || len(pos) != 1 || *tenant == "" {
		return usageErr("secret", "usage: secret set NAME --tenant T [--plan] < VALUE")
	}
	b, err := io.ReadAll(io.LimitReader(Stdin, secrets.MaxValue+1))
	if err != nil {
		return fail(fmt.Errorf("reading the value from stdin: %v", err))
	}
	defer clear(b)
	if len(b) == 0 {
		return usageErr("secret", "the value is empty: give it on stdin")
	}
	if len(b) > secrets.MaxValue {
		return usageErr("secret", fmt.Sprintf("the value is over %d bytes", secrets.MaxValue))
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	rep, err := c.SecretSet(cx, TenantPath(*tenant), pos[0], b, *planOnly)
	if err != nil {
		return fail(err)
	}
	if *planOnly || len(rep.Plan.Rejections) > 0 {
		PrintPlan(Out, TenantPath(*tenant), rep.Plan)
		if len(rep.Plan.Rejections) > 0 {
			return ExitRejected
		}
		return ExitOK
	}
	if !rep.Changed {
		fmt.Fprintf(Out, "unchanged: secret %s is already this value, version %d\n", pos[0], rep.Version)
		return ExitOK
	}
	fmt.Fprintf(Out, "secret %s: version %d\n", pos[0], rep.Version)
	if rep.Result != nil {
		PrintResult(Out, *rep.Result)
	}
	return ExitOK
}
