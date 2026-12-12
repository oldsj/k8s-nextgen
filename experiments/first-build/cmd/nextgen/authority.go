package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority"
	"github.com/oldsj/k8s-nextgen/internal/cli"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

const authorityUsage = "authority --dir DIR [--secret-key F]   (prints the cluster's authority's pin, for --authority)\n" +
	"       nextgen authority root [--dir DIR | --server URL]   (prints the route authority's root, PEM: the certificate a device installs to trust the routes under the cluster's own domain)"

// The mode is added here, not in main.go's table, so this track's change to the binary stays
// in its own files (plans/node-link.md, coordination with stage 3).
func init() { modes["authority"] = mode{authorityUsage, runAuthority} }

// runAuthority prints the pin of the cluster's authority: `sha256:` and the hex SHA-256 of its
// key's SubjectPublicKeyInfo, derived from the secrets root key (internal/authority). It reads
// the root key and DIR/secrets.sealed, and writes nothing: a directory with no sealed file is
// refused, so it never makes a key.
//
// `authority root` prints the route authority's root, read through the API (internal/cli,
// authority.go); `authority test-sign` is a test hook (testSign).
func runAuthority(args []string) int {
	if len(args) > 0 && args[0] == "root" {
		return cli.AuthorityRoot(args[1:])
	}
	if len(args) > 0 && args[0] == "test-sign" {
		return testSign(args[1:])
	}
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
	sp, err := openSecrets(*dir, *key)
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

// openSecrets opens DIR's sealed file under the root key, refusing a directory with none, so
// it never makes a key.
func openSecrets(dir, key string) (*secrets.File, error) {
	if _, err := os.Stat(filepath.Join(dir, secrets.FileName)); err != nil {
		return nil, fmt.Errorf("%s holds no %s: the cluster's authority comes from the root key that sealed it; start the control plane once to make the cluster (%v)", dir, secrets.FileName, err)
	}
	if key == "" {
		var err error
		if key, err = secrets.DefaultKeyPath(dir); err != nil {
			return nil, err
		}
	}
	return secrets.Open(dir, key)
}

// testSign is a test hook, refused without NEXTGEN_TEST_HOOKS=1 (scripts/first-cert.sh, 5.4): it
// makes the route authority for --domain from the secrets root key, as the server does, and
// signs a certificate for --name with no check that the name is under the domain, which the
// server's Issue refuses. It writes the root, the chain and the key (mode 0600) into --out, so a
// script can serve the certificate and show that a client trusting the root refuses it. It
// derives the route authority's key outside the server, which nothing that ships may do.
func testSign(args []string) int {
	fs := flag.NewFlagSet("authority test-sign", flag.ContinueOnError)
	dir := fs.String("dir", "", "the control plane's directory")
	key := fs.String("secret-key", "", "the secret provider's root key")
	domain := fs.String("domain", "", "the cluster's own domain")
	name := fs.String("name", "", "the name to sign for")
	out := fs.String("out", "", "the folder for root.pem, chain.pem and key.pem")
	if fs.Parse(args) != nil || fs.NArg() > 0 || *dir == "" || *domain == "" || *name == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen authority test-sign --dir DIR [--secret-key F] --domain D --name N --out FOLDER   (a test hook: NEXTGEN_TEST_HOOKS=1)")
		return exitError
	}
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		fmt.Fprintln(os.Stderr, "nextgen authority test-sign: a test hook; it needs NEXTGEN_TEST_HOOKS=1")
		return exitError
	}
	fail := func(err error) int {
		fmt.Fprintln(os.Stderr, "nextgen authority test-sign:", err)
		return exitError
	}
	sp, err := openSecrets(*dir, *key)
	if err != nil {
		return fail(err)
	}
	seed := sp.AuthoritySeed()
	ra, err := authority.NewRoute(seed, *domain)
	clear(seed)
	if err != nil {
		return fail(err)
	}
	is, err := ra.IssueAnyNameForTest([]string{*name}, time.Now(), authority.RouteLife)
	if err != nil {
		return fail(err)
	}
	for f, b := range map[string][]byte{"root.pem": ra.RootPEM(), "chain.pem": []byte(is.ChainPEM), "key.pem": is.KeyPEM} {
		if err := os.WriteFile(filepath.Join(*out, f), b, 0o600); err != nil {
			return fail(err)
		}
	}
	clear(is.KeyPEM)
	fmt.Printf("signed %s with the route authority for %s (root %s), with no check of the name: a test hook\n", *name, *domain, ra.Fingerprint())
	return exitOK
}
