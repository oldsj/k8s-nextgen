// Command agent runs the tracer bullet's node agent on its own, until cmd/tb has an agent mode.
package main

import (
	"fmt"
	"os"

	"tracerbullet/internal/nodeagent"
)

func main() {
	if err := nodeagent.Main(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "agent:", err)
		os.Exit(1)
	}
}
