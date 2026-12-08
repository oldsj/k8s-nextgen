// Package crashpoint kills the process at named points, so a test can show
// what a restart recovers. A point is armed by the environment variable
// NEXTGEN_CRASH=<name>[@n], read once at start; it fires on the nth hit
// (default 1). The points are always built in.
package crashpoint

import (
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var (
	armed, atHit = parse(os.Getenv("NEXTGEN_CRASH"))

	mu   sync.Mutex
	hits int
)

func parse(v string) (string, int) {
	name, n, found := strings.Cut(v, "@")
	if !found {
		return name, 1
	}
	at, err := strconv.Atoi(n)
	if err != nil || at < 1 {
		at = 1
	}
	return name, at
}

// Hit kills the process if name is armed and this is its nth hit.
func Hit(name string) {
	if name != armed || !count() {
		return
	}
	kill(name)
}

// During marks a call that may take a while. If name is armed and this is
// its nth hit or later, the process is killed 200 µs into the call if the
// call is still running then; a call that ends sooner leaves the point
// armed for the next call. The caller runs end when the call returns.
func During(name string) (end func()) {
	if name != armed || !count() {
		return func() {}
	}
	t := time.AfterFunc(200*time.Microsecond, func() { kill(name) })
	return func() {
		if !t.Stop() {
			select {} // the kill is under way
		}
	}
}

// count records a hit and reports whether the point should fire.
func count() bool {
	mu.Lock()
	defer mu.Unlock()
	hits++
	return hits >= atHit
}

// Check refuses an armed name that is not among the known ones.
func Check(known []string) error {
	if armed == "" || slices.Contains(known, armed) {
		return nil
	}
	return fmt.Errorf("NEXTGEN_CRASH names unknown crash point %q; known: %s", armed, strings.Join(known, ", "))
}

func kill(name string) {
	fmt.Fprintf(os.Stderr, "crash point %s\n", name)
	syscall.Kill(os.Getpid(), syscall.SIGKILL)
	select {}
}
