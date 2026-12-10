package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// What refers to an object (plans/referrers.md). The mode registers itself here so that the
// mode table in main.go is not edited.
func init() { modes["referrers"] = mode{cli.ReferrersUsage, cli.Referrers} }
