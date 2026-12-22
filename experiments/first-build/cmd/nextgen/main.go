// Command nextgen is the one binary: the server, the client commands, token, test and debug.

package main

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/cli"
	"os"
	"sort"
)

type mode struct {
	usage string
	run   func(args []string) int
}

// modes is the binary's mode table.
var modes = map[string]mode{
	"load":       {"load --tenant T --concurrency N --duration D --prefix P [--pause D] | load --tenant T --churn N --every D --duration D --prefix P", cli.Load},
	"usage":      {cli.UsageUsage, cli.Usage},
	"probe":      {cli.ProbeUsage, cli.Probe},
	"test":       {"test crash POINT[@N]   (the server needs NEXTGEN_TEST_HOOKS=1)", cli.Test},
	"check":      {"check outcomes", cli.Check},
	"plan":       {"plan -f FILE --tenant T [--timing]   (the same as apply -f FILE --tenant T --plan)", cli.Plan},
	"apply":      {"apply -f FILE --tenant T [--request-id ID] [--timing] [--wait|--no-wait] [--recover [--run NAME]...] | apply -f FILE --tenant T --plan (prints what plan -f prints, writes nothing) | apply --approval A --tenant T [--request-id ID] [--wait|--no-wait]   (" + cli.ApplyExits + ")", cli.Apply},
	"approve":    {"approve -f FILE --tenant T [--request-id ID]", cli.Approve},
	"delete":     {"delete KIND NAME --tenant T [--request-id ID]", cli.Delete},
	"volume":     {cli.VolumeUsage, cli.Volume},
	"server":     {serverUsage, runServer},
	"view":       {"view workload NAME --tenant T [--field F] | view volume NAME --tenant T", cli.View},
	"node":       {"node NAME [--field incarnation|session|refusals|key|run|classes|runtime] | node remove NAME", cli.Node},
	"explain":    {"explain --changeset C | --request R [--actor A] | --id ID | KIND NAME --tenant T [--json] [--field F]", cli.Explain},
	"get":        {"get KIND NAME --tenant T [--at INDEX|TIME] [--field F] | get --id ID [--at INDEX|TIME]", cli.Get},
	"list":       {"list KIND --tenant T [--at INDEX|TIME]", cli.List},
	"diff":       {"diff --from A --to B (--id ID | --tenant T)", cli.Diff},
	"history":    {"history --id ID", cli.History},
	"changesets": {"changesets --tenant T", cli.Changesets},
	"decisions":  {"decisions --from INDEX [--tenant T] [--workload NAME | --target ID] [--kind K] [--count]", cli.Decisions},
	"subscribe":  {"subscribe --from 1.0 [--kind K] [--tenant T]", cli.Subscribe},
	"status":     {"status [--field F]", cli.Status},
	"snapshot":   {"snapshot", cli.Snapshot},
	"id":         {"id", cli.ID},
	"secret":     {cli.SecretUsage, cli.Secret},
	"sign-in":    {cli.SignInUsage, cli.SignIn},
	"token":      {"token add --file F (--person P [--agent A] --role admin|reader [--tenant T] [--expires D] | --node NAME) [--out CREDENTIAL [--server URL] [--authority PIN]] | token list --file F | token remove --file F (--person P [--agent A] | --node NAME | --hash PREFIX)", cli.Token},
	"log":        {logUsage, runLog},
	"logs":       {cli.LogsUsage, cli.Logs},
	"restore":    {restoreUsage, runRestore},
	"backup":     {backupUsage, runBackup},
	"debug":      {debugUsage, runDebug},
	"domain":     {domainUsage, runDomain},
	"fake":       {fakeUsage, runFake},
	"agent":      {agentUsage, runAgent},
	"supervise":  {superviseUsage, runSupervise},
}

// Exit codes: 0 ok, 1 error, 2 rejected, 3 over its share, 4 connection lost; apply's wait adds
// 5, an outcome failed or a diagnosis is open, and 6, the wait ended first (cli.ApplyExits).
const (
	exitOK       = 0
	exitError    = 1
	exitRejected = 2
)

// `nextgen backup now` (plans/release-13.md, slice N), beside the backup modes the other files
// add; this file's init runs after theirs, so it wraps them all.
func init() {
	prev := modes["backup"]
	modes["backup"] = mode{
		usage: prev.usage + "\n       nextgen " + cli.BackupNowUsage,
		run: func(args []string) int {
			if len(args) > 0 && args[0] == "now" {
				return cli.BackupNow(args[1:])
			}
			return prev.run(args)
		},
	}
}

// `nextgen volume aside list|remove` (plans/home-in-shadow.d/room1.md): the copies set aside on
// this node. volumerestore.go's init, which runs after this one, wraps this in turn.
func init() {
	prev := modes["volume"]
	modes["volume"] = mode{prev.usage + " | " + cli.VolumeAsideUsage, func(args []string) int {
		if len(args) > 0 && args[0] == "aside" {
			return cli.VolumeAside(args[1:])
		}
		return prev.run(args)
	}}
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(exitError)
	}
	m, ok := modes[os.Args[1]]
	if !ok {
		fmt.Fprintf(os.Stderr, "nextgen: no mode %q\n", os.Args[1])
		usage()
		os.Exit(exitError)
	}
	os.Exit(m.run(os.Args[2:]))
}

func usage() {
	var names []string
	for n := range modes {
		names = append(names, n)
	}
	sort.Strings(names)
	fmt.Fprintln(os.Stderr, "usage:")
	for _, n := range names {
		fmt.Fprintf(os.Stderr, "  nextgen %s\n", modes[n].usage)
	}
}
