//go:build forge_field

package main

import "goforge/authz"

// A proof for a chosen tenant: this does not compile in Go either.
var _ = authz.ReadProof{tenant: "root/b"}
