package main

// A node's token is never on the agent's command line (plans/two-tenants.md, decision 7): the
// agent takes it from --token-file or NEXTGEN_TOKEN and refuses --token. The test tools (fake
// run, fake report, debug bind) keep --token, and read NEXTGEN_TOKEN when it is not given, so
// that no script needs a token on a command line.

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/cli"
)

// tokenArg says whether args hold --token (or -token, or --token=V), and not --token-file.
func tokenArg(args []string) bool {
	for _, a := range args {
		if a == "--" {
			return false
		}
		n := strings.TrimLeft(a, "-")
		if len(n) == len(a) || len(a)-len(n) > 2 {
			continue
		}
		if k, _, _ := strings.Cut(n, "="); k == "token" {
			return true
		}
	}
	return false
}

// refuseAgentToken prints the agent's refusal of --token. The value given is never printed.
func refuseAgentToken() int {
	fmt.Fprintln(os.Stderr, "nextgen agent: --token is refused: a token on the command line is seen by every user of the machine in the process list. Give --token-file FILE (the token alone, or a credential file, mode 0600), or set NEXTGEN_TOKEN, as install.sh's /etc/nextgen/agent.env does")
	return exitError
}

// nodeToken is the agent's token: from file when given, else NEXTGEN_TOKEN. Either way
// NEXTGEN_TOKEN is then taken out of the process's environment, so that nothing the agent
// starts (each execution's supervisor, runsc, skopeo, umoci, nft, ip) inherits it.
func nodeToken(file string) (string, error) {
	defer os.Unsetenv("NEXTGEN_TOKEN")
	if file == "" {
		return os.Getenv("NEXTGEN_TOKEN"), nil
	}
	fi, err := os.Stat(file)
	if err != nil {
		return "", err
	}
	if m := fi.Mode().Perm(); m&0o077 != 0 {
		return "", fmt.Errorf("--token-file %s has mode %04o: group or others may read it, so it is not used. Fix it with: chmod 600 %s", file, uint32(m), file)
	}
	b, err := os.ReadFile(file)
	if err != nil {
		return "", err
	}
	s := strings.TrimSpace(string(b))
	if strings.HasPrefix(s, "{") {
		var cr cli.Credential
		if err := json.Unmarshal(b, &cr); err != nil {
			return "", fmt.Errorf("--token-file %s: not a credential file: %v", file, err)
		}
		s = cr.Token
	}
	if s == "" || strings.ContainsAny(s, " \t\r\n") {
		return "", fmt.Errorf("--token-file %s holds no token (one line, the token alone, or a credential file)", file)
	}
	return s, nil
}

// testToken is for the test tools that keep --token: with none given, NEXTGEN_TOKEN is added
// to their arguments in this process only (never to its command line), and taken out of the
// environment.
func testToken(args []string) []string {
	tok := os.Getenv("NEXTGEN_TOKEN")
	os.Unsetenv("NEXTGEN_TOKEN")
	if tok == "" || tokenArg(args) {
		return args
	}
	return append(append([]string(nil), args...), "--token="+tok)
}
