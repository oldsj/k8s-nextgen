package cli

import (
	"encoding/json"
	"flag"
	"fmt"
	"strings"
)

const FilesUsage = "files --tenant T [--json]"

// Files prints a tenant's stored file contents (plans/release-11.md, decision 7): each one's
// SHA-256, size and the workloads whose files use it, and the tenant's bytes against its files
// quota. It never prints a content; `get file_content NAME` reads one.
func Files(args []string) int {
	fs := flag.NewFlagSet("files", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	asJSON := fs.Bool("json", false, "print the reply as JSON")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("files", err.Error())
	}
	if *tenant == "" || len(pos) != 0 {
		return usageErr("files", "usage: "+FilesUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	rep, err := c.Files(cx, TenantPath(*tenant))
	if err != nil {
		return fail(err)
	}
	if *asJSON {
		b, _ := json.MarshalIndent(rep, "", "  ")
		fmt.Fprintln(Out, string(b))
		return ExitOK
	}
	live := 0
	for _, x := range rep.Contents {
		if x.State == "live" {
			live++
		}
	}
	fmt.Fprintf(Out, "read at index %s\n", rep.Index)
	fmt.Fprintf(Out, "tenant %s holds %d contents, %d bytes, of its files quota of %d\n", rep.Tenant, live, rep.Held, rep.Quota)
	for _, x := range rep.Contents {
		state := ""
		if x.State != "live" {
			state = " (" + x.State + ", not counted)"
		}
		used := "used by no workload"
		if len(x.Workloads) > 0 {
			files := "files"
			if x.Files == 1 {
				files = "file"
			}
			used = fmt.Sprintf("%d %s, workload %s", x.Files, files, strings.Join(x.Workloads, ", "))
		}
		fmt.Fprintf(Out, "  sha256 %s %d bytes%s: %s\n", x.SHA256, x.Size, state, used)
	}
	return ExitOK
}
