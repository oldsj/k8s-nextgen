package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"

	"github.com/oldsj/k8s-nextgen/internal/authority"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

const authorityUsage = "authority --dir DIR [--secret-key F]   (prints the cluster's authority's pin, for --authority)"

// The mode is added here, not in main.go's table, so this track's change to the binary stays
// in its own files (plans/node-link.md, coordination with stage 3).
func init() { modes["authority"] = mode{authorityUsage, runAuthority} }

// runAuthority prints the pin of the cluster's authority: `sha256:` and the hex SHA-256 of its
// key's SubjectPublicKeyInfo, derived from the secrets root key (internal/authority). It reads
// the root key and DIR/secrets.sealed, and writes nothing: a directory with no sealed file is
// refused, so it never makes a key.
func runAuthority(args []string) int {
	fs := flag.NewFlagSet("authority", flag.ContinueOnError)
	dir := fs.String("dir", "", "the control plane's directory")
	key := fs.String("secret-key", "", "the secret provider's root key (default as for `nextgen server`)")
	if fs.Parse(args) != nil || fs.NArg() > 0 || *dir == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+authorityUsage)
		return exitError
	}
	fail := func(err error) int {
		fmt.Fprintln(os.Stderr, "nextgen authority:", err)
		return exitError
	}
	if _, err := os.Stat(filepath.Join(*dir, secrets.FileName)); err != nil {
		return fail(fmt.Errorf("%s holds no %s: the cluster's authority comes from the root key that sealed it; start the control plane once to make the cluster (%v)", *dir, secrets.FileName, err))
	}
	if *key == "" {
		var err error
		if *key, err = secrets.DefaultKeyPath(*dir); err != nil {
			return fail(err)
		}
	}
	sp, err := secrets.Open(*dir, *key)
	if err != nil {
		return fail(err)
	}
	seed := sp.AuthoritySeed()
	pin, err := authority.PinOf(seed)
	clear(seed)
	if err != nil {
		return fail(err)
	}
	fmt.Println(pin)
	return exitOK
}
