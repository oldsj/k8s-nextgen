package cli

import (
	"flag"
	"fmt"
)

// RestoreLive is `nextgen restore live`: a person says this restored control plane is the
// live one. Until then it writes nothing outside its machine (DNS records, certificate
// orders and their challenges), because a copy of a control plane shares the cluster's
// identity and root key and nothing outside can tell the two apart. The server records who
// said it and when. It needs a person's token with the admin role.
func RestoreLive(args []string) int {
	fs := flag.NewFlagSet("restore live", flag.ContinueOnError)
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 0 {
		return usageErr("restore", "usage: restore live [--server URL | --dir D]")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	out, err := c.RestoreLive(cx)
	if err != nil {
		return fail(err)
	}
	fmt.Fprintf(Out, "live: %s said at %s that this control plane, restored from %s, is the live one\n", out.By, out.At.UTC().Format("2006-01-02T15:04:05Z"), out.Backup)
	fmt.Fprintln(Out, "  its writes outside this machine run from now: DNS records, certificate orders and their challenges")
	return ExitOK
}
