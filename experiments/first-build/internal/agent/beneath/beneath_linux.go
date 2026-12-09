//go:build linux

// Package beneath does file operations under a directory whose content the agent does not
// control: an unpacked image's root, or a volume's filesystem. A path is resolved by the
// kernel beneath the directory (openat2, Linux 5.6), so no symlink in it, absolute or with
// "..", reaches a file outside. Every operation after the resolution works on the file
// descriptor it returned, never on a path string again, so nothing can be swapped between a
// check and its use.
//
// The agent runs as root, and an image is chosen by whoever may write a workload. A path
// built with filepath.Join and handed to os.MkdirAll, os.Remove, os.WriteFile, os.Chown or
// os.Chmod follows the image's symlinks onto the node's own files; this package is what such
// a call uses in their place.
package beneath

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// Root is a directory that paths are resolved beneath.
type Root struct {
	fd      int
	name    string // for errors
	resolve uint64
}

// Open opens dir as a root. Symlinks beneath it are followed as a process whose root is dir
// would follow them (RESOLVE_IN_ROOT): an absolute link, or one with "..", stays inside. dir
// itself must be a directory and not a symlink.
func Open(dir string) (*Root, error) {
	return open(dir, unix.RESOLVE_IN_ROOT|unix.RESOLVE_NO_MAGICLINKS)
}

// OpenNoLinks opens dir as a root in which any symlink in a path is an error
// (RESOLVE_BENEATH with RESOLVE_NO_SYMLINKS). It is for a path that is later given to
// another program as a string, which would follow a link the ordinary way.
func OpenNoLinks(dir string) (*Root, error) {
	return open(dir, unix.RESOLVE_BENEATH|unix.RESOLVE_NO_SYMLINKS|unix.RESOLVE_NO_MAGICLINKS)
}

func open(dir string, resolve uint64) (*Root, error) {
	fd, err := unix.Open(dir, unix.O_PATH|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: dir, Err: err}
	}
	return &Root{fd: fd, name: dir, resolve: resolve}, nil
}

// Close releases the root.
func (r *Root) Close() error { return unix.Close(r.fd) }

// parts splits a path beneath the root into its components. "", "." and ".." are refused:
// callers name what they mean.
func parts(rel string) ([]string, error) {
	ps := strings.Split(strings.Trim(rel, "/"), "/")
	for _, p := range ps {
		if p == "" || p == "." || p == ".." || strings.ContainsRune(p, 0) {
			return nil, fmt.Errorf("%q is not a path beneath a root", rel)
		}
	}
	return ps, nil
}

// openat2 is unix.Openat2, retried while the kernel asks (EINTR, and EAGAIN when a rename
// raced the resolution).
func openat2(dirfd int, path string, how *unix.OpenHow) (int, error) {
	for i := 0; ; i++ {
		fd, err := unix.Openat2(dirfd, path, how)
		if (err == unix.EINTR || err == unix.EAGAIN) && i < 64 {
			continue
		}
		if err == unix.ENOSYS {
			return -1, errors.New("this kernel has no openat2 (Linux 5.6); the agent does not touch an image's files without it")
		}
		return fd, err
	}
}

func (r *Root) fail(op, rel string, err error) error {
	switch err {
	case unix.ELOOP:
		return fmt.Errorf("%s %s beneath %s: a symlink in the path is not followed, or loops", op, rel, r.name)
	case unix.EXDEV:
		return fmt.Errorf("%s %s beneath %s: the path leaves the directory", op, rel, r.name)
	}
	return fmt.Errorf("%s %s beneath %s: %w", op, rel, r.name, err)
}

// dir opens rel as a directory beneath the root, making the components that are missing with
// mode. The caller closes the descriptor, which is an O_PATH one.
func (r *Root) dir(rel string, mode uint32) (int, error) {
	cur, err := unix.Dup(r.fd)
	if err != nil {
		return -1, err
	}
	unix.CloseOnExec(cur)
	if strings.Trim(rel, "/") == "" {
		return cur, nil
	}
	ps, err := parts(rel)
	if err != nil {
		unix.Close(cur)
		return -1, err
	}
	for i, p := range ps {
		// Resolved from the root each time, so that a link's ".." and "/" mean the root's.
		fd, err := openat2(r.fd, strings.Join(ps[:i+1], "/"), &unix.OpenHow{
			Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC, Resolve: r.resolve})
		if err == unix.ENOENT {
			// Missing in cur, which is beneath the root. mkdirat does not follow a link in
			// its last component: a dangling symlink there is EEXIST, an error. The new
			// directory is then opened by its own name, refusing any link.
			if err = unix.Mkdirat(cur, p, mode); err == unix.EEXIST {
				unix.Close(cur)
				return -1, fmt.Errorf("%s beneath %s is a symlink that leads to no directory inside it; it is not followed outside",
					strings.Join(ps[:i+1], "/"), r.name)
			} else if err == nil {
				fd, err = openat2(cur, p, &unix.OpenHow{
					Flags:   unix.O_PATH | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC,
					Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS})
			}
		}
		unix.Close(cur)
		if err != nil {
			return -1, r.fail("making directory", strings.Join(ps[:i+1], "/"), err)
		}
		cur = fd
	}
	return cur, nil
}

// split is rel's directory and its last component.
func split(rel string) (dir, base string, err error) {
	ps, err := parts(rel)
	if err != nil {
		return "", "", err
	}
	return strings.Join(ps[:len(ps)-1], "/"), ps[len(ps)-1], nil
}

// MkdirAll makes rel and its missing parents beneath the root, each with mode. An existing
// directory is left as it is.
func (r *Root) MkdirAll(rel string, mode uint32) error {
	fd, err := r.dir(rel, mode)
	if err != nil {
		return err
	}
	return unix.Close(fd)
}

// WriteFile puts a new regular file at rel with content and mode, making missing parents
// 0755. What was at rel is removed first, whatever it was: a symlink there is removed, never
// followed, and the file is created exclusively, so the bytes land in a file this call made.
func (r *Root) WriteFile(rel string, content []byte, mode uint32) error {
	d, base, err := split(rel)
	if err != nil {
		return err
	}
	dfd, err := r.dir(d, 0o755)
	if err != nil {
		return err
	}
	defer unix.Close(dfd)
	if err := unix.Unlinkat(dfd, base, 0); err != nil && err != unix.ENOENT {
		return r.fail("removing", rel, err)
	}
	fd, err := openat2(dfd, base, &unix.OpenHow{
		Flags:   unix.O_WRONLY | unix.O_CREAT | unix.O_EXCL | unix.O_NOFOLLOW | unix.O_CLOEXEC,
		Mode:    uint64(mode & 0o7777),
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS})
	if err != nil {
		return r.fail("creating", rel, err)
	}
	f := os.NewFile(uintptr(fd), rel)
	if _, err := f.Write(content); err != nil {
		f.Close()
		return r.fail("writing", rel, err)
	}
	if err := f.Chmod(os.FileMode(mode & 0o777)); err != nil { // the umask does not apply
		f.Close()
		return r.fail("setting the mode of", rel, err)
	}
	return f.Close()
}

// Remove removes the file or symlink at rel, or the empty directory. A symlink is removed
// itself. What is missing is not an error.
func (r *Root) Remove(rel string) error {
	d, base, err := split(rel)
	if err != nil {
		return err
	}
	dfd, err := openat2(r.fd, d, &unix.OpenHow{Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_CLOEXEC, Resolve: r.resolve})
	if d == "" {
		dfd, err = unix.Dup(r.fd)
	}
	if err == unix.ENOENT {
		return nil
	}
	if err != nil {
		return r.fail("removing", rel, err)
	}
	defer unix.Close(dfd)
	err = unix.Unlinkat(dfd, base, 0)
	if err == unix.EISDIR {
		err = unix.Unlinkat(dfd, base, unix.AT_REMOVEDIR)
	}
	if err != nil && err != unix.ENOENT {
		return r.fail("removing", rel, err)
	}
	return nil
}

// Chown gives the existing file or directory at rel to uid and gid. A symlink at rel is an
// error: neither it nor its target is changed.
func (r *Root) Chown(rel string, uid, gid int) error {
	fd, err := r.existing(rel)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if err := unix.Fchownat(fd, "", uid, gid, unix.AT_EMPTY_PATH); err != nil {
		return r.fail("changing the owner of", rel, err)
	}
	return nil
}

// Chmod sets the mode of the existing file or directory at rel. A symlink at rel is an error.
func (r *Root) Chmod(rel string, mode uint32) error {
	fd, err := r.existing(rel)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	// fchmod refuses an O_PATH descriptor; its /proc entry names the same open file, with no
	// path to resolve again.
	if err := unix.Chmod(fmt.Sprintf("/proc/self/fd/%d", fd), mode&0o7777); err != nil {
		return r.fail("setting the mode of", rel, err)
	}
	return nil
}

// existing opens what is at rel, beneath the root, and refuses a symlink there.
func (r *Root) existing(rel string) (int, error) {
	if _, err := parts(rel); err != nil {
		return -1, err
	}
	fd, err := openat2(r.fd, strings.Trim(rel, "/"), &unix.OpenHow{
		Flags: unix.O_PATH | unix.O_NOFOLLOW | unix.O_CLOEXEC, Resolve: r.resolve})
	if err != nil {
		return -1, r.fail("opening", rel, err)
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		unix.Close(fd)
		return -1, r.fail("opening", rel, err)
	}
	if st.Mode&unix.S_IFMT == unix.S_IFLNK {
		unix.Close(fd)
		return -1, fmt.Errorf("%s beneath %s is a symlink; it is not followed and not changed", rel, r.name)
	}
	return fd, nil
}
