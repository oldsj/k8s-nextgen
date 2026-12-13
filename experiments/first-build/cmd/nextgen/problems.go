package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// What is wrong now in a tenant (plans/one-application.md, slice X). The mode registers itself
// here so that the mode table in main.go is not edited.
func init() { modes["problems"] = mode{cli.ProblemsUsage, cli.Problems} }
