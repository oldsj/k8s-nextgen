package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// Authoring in TypeScript (plans/stage5.md, slice 1). plan, apply and approve take a .ts file
// through their own -f; these two modes are new, and register themselves here so that the
// mode table in main.go is not edited.
func init() {
	modes["types"] = mode{cli.TypesUsage, cli.Types}
	modes["evaluate"] = mode{cli.EvaluateUsage, cli.Evaluate}
}
