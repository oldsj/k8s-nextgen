package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// `volume restore` (plans/one-application.md, slice R) beside `volume replace`: the mode
// "volume" sends restore here and every other verb on to the mode as main.go declares it.
func init() {
	replace := modes["volume"]
	modes["volume"] = mode{replace.usage + " | " + cli.VolumeRestoreUsage, func(args []string) int {
		if len(args) > 0 && args[0] == "restore" {
			return cli.VolumeRestore(args[1:])
		}
		return replace.run(args)
	}}
}
