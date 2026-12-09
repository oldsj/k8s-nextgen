package main

import (
	"flag"
	"os"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authority/trust"
)

// authorityFlag is a dialer's --authority: the cluster's authority pin, or several separated
// by commas, as `nextgen authority --dir DIR` prints it. It defaults to $NEXTGEN_AUTHORITY.
func authorityFlag(fs *flag.FlagSet) *string {
	return fs.String("authority", os.Getenv("NEXTGEN_AUTHORITY"), "the cluster's authority pin, sha256:HEX[,sha256:HEX] (default $NEXTGEN_AUTHORITY); https:// needs it")
}

// dialPins reads --authority. Empty is no pin: a plain loopback URL needs none, and
// nodeproto.CheckServer refuses https:// without one.
func dialPins(s string) ([]string, error) {
	if strings.TrimSpace(s) == "" {
		return nil, nil
	}
	return trust.ParsePins(s)
}
