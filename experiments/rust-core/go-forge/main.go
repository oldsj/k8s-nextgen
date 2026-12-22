// Command goforge shows what Go allows with the shapes the Rust slice refuses at compile time.
// Everything here compiles; forge_field.go, built with -tags forge_field, does not.
package main

import (
	"fmt"

	"goforge/authz"
)

// decide stands for a controller's function given a read view.
func decide(v authz.View) {
	v.Objects()["api"] = "changed" // writes through the view: compiles
}

func main() {
	var zero authz.ReadProof   // the zero value of an exported struct: compiles
	empty := authz.ReadProof{} // an empty literal: compiles, though its field is unexported
	kept := zero               // any proof copies, and outlives its request
	fmt.Printf("zero proof names tenant %q; empty literal %q; copy %q\n", zero.Tenant(), empty.Tenant(), kept.Tenant())

	v := authz.NewView()
	decide(v)
	fmt.Printf("after decide, the view's api is %q\n", v.Objects()["api"])
}
