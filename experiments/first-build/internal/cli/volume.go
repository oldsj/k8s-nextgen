package cli

import "flag"

// VolumeUsage is the volume command's usage.
const VolumeUsage = "volume replace NAME --empty --tenant T [--plan]"

// Volume is `volume replace NAME --empty` (plans/home-trial.md, C6): it acknowledges that a
// pinned volume's data is lost, so its workloads start again with the volume empty, on the
// node their next placement chooses. --plan shows what it would do.
func Volume(args []string) int {
	if len(args) == 0 || args[0] != "replace" {
		return usageErr("volume", "usage: "+VolumeUsage)
	}
	fs := flag.NewFlagSet("volume replace", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the volume's tenant")
	empty := fs.Bool("empty", false, "acknowledge that the volume's data is gone and it starts empty")
	planOnly := fs.Bool("plan", false, "show the plan and write nothing")
	cf := connFlags(fs)
	pos, err := Parse(fs, args[1:])
	if err != nil || len(pos) != 1 || *tenant == "" {
		return usageErr("volume", "usage: "+VolumeUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	out, err := c.VolumeReplace(cx, TenantPath(*tenant), pos[0], *empty, *planOnly)
	if err != nil {
		return fail(err)
	}
	if out.Plan != nil {
		PrintPlan(Out, TenantPath(*tenant), *out.Plan)
		if len(out.Plan.Rejections) > 0 {
			return ExitRejected
		}
		return ExitOK
	}
	if out.Result == nil {
		return ExitError
	}
	PrintResult(Out, *out.Result)
	return ExitOK
}
