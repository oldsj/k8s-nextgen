//go:build linux

package sandbox

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"

	"github.com/oldsj/k8s-nextgen/internal/agent/beneath"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// Declared files on the node (plans/home-cluster.md, 1.2).
//
// An execution's files are in one directory of its own, beside its bundle: the execution's
// directory and this one are mode 0700 and owned by root, so only root reaches the copies,
// whatever each file's own owner and mode. Each file is a read-only OCI bind mount, which
// runsc's gofer serves to the sandbox's kernel from inside its own mount namespace: no mount
// of it is made in the node's. The directory is removed at the execution's cleanup, so after
// an end no copy of a declared file stays on the node; its record keeps each one's path, size
// and SHA-256.

// FileError is a declared file the node could not deliver, and why: the execution fails
// before its process runs, and the report names the file (R0114).
type FileError struct {
	Path string
	Err  error
}

func (e *FileError) Error() string { return "file " + e.Path + ": " + e.Err.Error() }

// WriteFiles writes an execution's declared files into dir, which it makes, and returns the
// read-only binds that put them in the sandbox. Each file's mount point is made beneath the
// bundle's rootfs first, with no symlink followed (beneath.MountPoint): a file whose parent
// directory is a symlink in the image is refused, and the instance does not start. uid and gid
// are the sandbox process's: a file is owned by its declared user, or by uid, and by gid.
func WriteFiles(dir, bundle string, uid, gid int, files []nodeproto.File) ([]Bind, error) {
	if err := os.Mkdir(dir, 0o700); err != nil {
		return nil, err
	}
	if err := os.Chmod(dir, 0o700); err != nil { // the umask does not apply
		return nil, err
	}
	root, err := beneath.OpenNoLinks(filepath.Join(bundle, "rootfs"))
	if err != nil {
		return nil, err
	}
	defer root.Close()
	var binds []Bind
	for i, f := range files {
		if err := root.MountPoint(f.Path); err != nil {
			return nil, &FileError{f.Path, err}
		}
		owner := uid
		if f.User >= 0 {
			owner = int(f.User)
		}
		src := filepath.Join(dir, strconv.Itoa(i))
		if err := writeOwned(src, f.Content, owner, gid, os.FileMode(f.Mode)); err != nil {
			return nil, &FileError{f.Path, fmt.Errorf("writing the node's copy: %v", err)}
		}
		binds = append(binds, Bind{Source: src, Dest: f.Path})
	}
	return binds, nil
}

// writeOwned creates p exclusively with content, then gives it its owner and mode.
func writeOwned(p string, content []byte, uid, gid int, mode os.FileMode) error {
	w, err := os.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := w.Write(content); err != nil {
		w.Close()
		return err
	}
	if err := w.Chown(uid, gid); err != nil {
		w.Close()
		return err
	}
	if err := w.Chmod(mode); err != nil {
		w.Close()
		return err
	}
	return w.Close()
}

// RemoveFiles removes an execution's files directory, dir, made by WriteFiles. One that was
// never made is not an error.
func RemoveFiles(dir string) error {
	if filepath.Base(dir) != "files" {
		return nil
	}
	return os.RemoveAll(dir)
}
