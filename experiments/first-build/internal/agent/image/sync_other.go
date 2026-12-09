//go:build !linux

package image

import "os"

// syncfs is an fsync of dir alone off Linux: the agent runs only on Linux, and this
// keeps the package building where the command line and control plane are built.
func syncfs(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Sync()
}
