// Package crashpoint kills the process at named points, so a test can show
// what a restart recovers. A point is armed by the environment variable
// NEXTGEN_CRASH=<name>[@n], read once at start, or by Arm at run time; it
// fires on the nth hit (default 1). The points are always built in.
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
	mu           sync.Mutex
	armed, atHit = parse(os.Getenv("NEXTGEN_CRASH"))
	hits         int
)

// Arm arms name to fire on its nth hit from now (n < 1 means 1), replacing any
// armed point. Hits before the call do not count.
func Arm(name string, n int) {
	if n < 1 {
		n = 1
	}
	mu.Lock()
	defer mu.Unlock()
	armed, atHit, hits = name, n, 0
}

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
	if !count(name) {
		return
	}
	kill(name)
}

// During marks a call that may take a while. If name is armed and this is
// its nth hit or later, the process is killed 200 µs into the call if the
// call is still running then; a call that ends sooner leaves the point
// armed for the next call. The caller runs end when the call returns.
func During(name string) (end func()) {
	if !count(name) {
		return func() {}
	}
	t := time.AfterFunc(200*time.Microsecond, func() { kill(name) })
	return func() {
		if !t.Stop() {
			select {} // the kill is under way
		}
	}
}

// count records a hit of name, if it is armed, and reports whether it should fire.
func count(name string) bool {
	mu.Lock()
	defer mu.Unlock()
	if name != armed {
		return false
	}
	hits++
	return hits >= atHit
}

// Check refuses an armed name that is not among the known ones.
func Check(known []string) error {
	mu.Lock()
	armed := armed
	mu.Unlock()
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
