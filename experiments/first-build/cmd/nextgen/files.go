package main

import "github.com/oldsj/k8s-nextgen/internal/cli"

// A tenant's stored file contents (plans/release-11.md, F1). The mode registers itself here so
// that the mode table in main.go is not edited.
func init() { modes["files"] = mode{cli.FilesUsage, cli.Files} }
