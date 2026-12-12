package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// `nextgen backup continue` (plans/lose-the-machine.md, L6; internal/cli/backupcontinue.go). The
// backup mode is dispatched in restore.go, which another slice holds; init adds it in front, as
// backup_restic.go and backup_offline.go do.
func init() {
	prev := modes["backup"]
	modes["backup"] = mode{
		usage: prev.usage + "\n       nextgen " + cli.BackupContinueUsage,
		run: func(args []string) int {
			if len(args) > 0 && args[0] == "continue" {
				return cli.BackupContinue(args[1:])
			}
			return prev.run(args)
		},
	}
}
