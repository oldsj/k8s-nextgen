//go:build linux

// Command probe runs inside a sandbox for verify/attack/noroot.sh. It prints who it is, its
// capability sets and NoNewPrivs, then tries setuid(0), and with "kill" lists the pids it can
// see and sends SIGKILL to each one but itself and pid 1.
package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"syscall"
)

func main() {
	fmt.Printf("probe %s uid=%d euid=%d gid=%d egid=%d\n", os.Args[0], os.Getuid(), os.Geteuid(), os.Getgid(), os.Getegid())
	if b, err := os.ReadFile("/proc/self/status"); err == nil {
		for _, l := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(l, "Cap") || strings.HasPrefix(l, "NoNewPrivs") || strings.HasPrefix(l, "Uid") {
				fmt.Println("probe", strings.Join(strings.Fields(l), " "))
			}
		}
	}
	err := syscall.Setuid(0)
	fmt.Printf("probe setuid(0): err=%v uid=%d euid=%d\n", err, os.Getuid(), os.Geteuid())
	if len(os.Args) > 1 && os.Args[1] == "kill" {
		ents, _ := os.ReadDir("/proc")
		var pids []string
		for _, e := range ents {
			if n, err := strconv.Atoi(e.Name()); err == nil {
				pids = append(pids, e.Name())
				if n != os.Getpid() && n != 1 {
					fmt.Printf("probe kill %d: %v\n", n, syscall.Kill(n, syscall.SIGKILL))
				}
			}
		}
		fmt.Printf("probe pids seen: %s\n", strings.Join(pids, " "))
		fmt.Printf("probe kill(-1): %v\n", syscall.Kill(-1, syscall.Signal(0)))
	}
}
