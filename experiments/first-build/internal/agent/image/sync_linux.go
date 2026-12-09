package image

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// syncfs writes out the file system that holds dir.
func syncfs(dir string) error {
	f, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := unix.Syncfs(int(f.Fd())); err != nil {
		return fmt.Errorf("syncfs %s: %v", dir, err)
	}
	return nil
}
