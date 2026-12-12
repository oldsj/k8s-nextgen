package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// The controller runtime's commands (plans/controllers.md, slice 2).
func init() {
	modes["controllers"] = mode{cli.ControllersUsage, cli.Controllers}
	modes["waits"] = mode{cli.WaitsUsage, cli.Waits}
	modes["audit"] = mode{cli.AuditUsage, cli.Audit}
	modes["what-if"] = mode{cli.WhatIfUsage, cli.WhatIf} // plans/what-if.md, W1
}
