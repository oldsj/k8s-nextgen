package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// Backups pointed at storage with one command, and a volume's backups listed from the install's
// own settings (plans/one-application.md, slice B). The backup mode is dispatched in restore.go
// and wrapped by backup_offline.go and backup_restic.go; this file's init runs after theirs (Go
// runs a package's files' init functions in the order of their names) and puts `backup target`
// and `backup list` with no repository named in front of them. `backup list` with --repo or
// --repos is still the command that needs no cluster.
func init() {
	prev := modes["backup"]
	modes["backup"] = mode{
		usage: prev.usage + "\n       nextgen " + cli.BackupTargetUsage + "\n       nextgen " + cli.BackupListUsage,
		run: func(args []string) int {
			if len(args) > 0 {
				switch {
				case args[0] == "target":
					return cli.BackupTarget(args[1:])
				case args[0] == "list" && !namesRepo(args[1:]):
					return cli.BackupList(args[1:])
				}
			}
			return prev.run(args)
		},
	}
}
