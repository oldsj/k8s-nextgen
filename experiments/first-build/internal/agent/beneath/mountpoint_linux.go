//go:build linux

package beneath

import (
	"fmt"
	"strings"

	"golang.org/x/sys/unix"
)

// MountPoint makes rel a place one file can be bound over, for a declared file
// (plans/home-cluster.md, 1.2). Each parent directory of rel is walked from the root one
// component at a time and never through a symlink: a missing one is made, 0755 and owned by
// the agent; one that is a symlink, or not a directory, is an error that names it as the image
// does (from "/"). At rel itself an empty regular file, 0444, is made when nothing is there; a
// regular file there is left as it is; a symlink there is removed, never followed, and the
// empty file made in its place; a directory or anything else there is an error. The errors
// name paths inside the image only, never the root's path on the node.
func (r *Root) MountPoint(rel string) error {
	ps, err := parts(rel)
	if err != nil {
		return err
	}
	name := func(i int) string { return "/" + strings.Join(ps[:i+1], "/") }
	cur, err := unix.Dup(r.fd)
	if err != nil {
		return err
	}
	defer func() { unix.Close(cur) }()
	noLinks := &unix.OpenHow{Flags: unix.O_PATH | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS}
	for i, p := range ps[:len(ps)-1] {
		var st unix.Stat_t
		err := unix.Fstatat(cur, p, &st, unix.AT_SYMLINK_NOFOLLOW)
		switch {
		case err == unix.ENOENT:
			if err := unix.Mkdirat(cur, p, 0o755); err != nil {
				return fmt.Errorf("making the directory %s in the image: %v", name(i), err)
			}
		case err != nil:
			return fmt.Errorf("reading %s in the image: %v", name(i), err)
		case st.Mode&unix.S_IFMT == unix.S_IFLNK:
			return fmt.Errorf("%s is a symbolic link in the image; a declared file is not written through it", name(i))
		case st.Mode&unix.S_IFMT != unix.S_IFDIR:
			return fmt.Errorf("%s is not a directory in the image", name(i))
		}
		fd, err := openat2(cur, p, noLinks)
		if err != nil {
			return fmt.Errorf("opening the directory %s in the image: %v", name(i), err)
		}
		unix.Close(cur)
		cur = fd
	}
	base, last := ps[len(ps)-1], name(len(ps)-1)
	var st unix.Stat_t
	err = unix.Fstatat(cur, base, &st, unix.AT_SYMLINK_NOFOLLOW)
	switch {
	case err == unix.ENOENT:
	case err != nil:
		return fmt.Errorf("reading %s in the image: %v", last, err)
	case st.Mode&unix.S_IFMT == unix.S_IFREG:
		return nil
	case st.Mode&unix.S_IFMT == unix.S_IFLNK:
		if err := unix.Unlinkat(cur, base, 0); err != nil {
			return fmt.Errorf("removing the symbolic link %s in the image: %v", last, err)
		}
	case st.Mode&unix.S_IFMT == unix.S_IFDIR:
		return fmt.Errorf("%s is a directory in the image; a file is not bound over a directory", last)
	default:
		return fmt.Errorf("%s in the image is neither a regular file nor a directory", last)
	}
	fd, err := openat2(cur, base, &unix.OpenHow{
		Flags: unix.O_WRONLY | unix.O_CREAT | unix.O_EXCL | unix.O_NOFOLLOW | unix.O_CLOEXEC, Mode: 0o444,
		Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_MAGICLINKS})
	if err != nil {
		return fmt.Errorf("making the mount point %s in the image: %v", last, err)
	}
	return unix.Close(fd)
}
