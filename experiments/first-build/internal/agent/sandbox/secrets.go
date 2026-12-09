//go:build linux

package sandbox

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// Secrets on the node (plans/home-trial.md, "Build log: C3").
//
// SecretsRoot is one ramfs mount, mode 0700, owned by root. ramfs lives in the page cache
// and is never written to swap, so a value in it is never on the node's disk. Each execution
// with secrets has one directory in it, named for the execution, which holds its files and,
// when a value is delivered in the environment, the config.json that carries it. The
// directory is removed when the execution is cleaned up, and the mount is gone with a reboot.
//
// How a value reaches the sandbox under runsc: each file is a read-only OCI bind mount of the
// host's ramfs file, which runsc's gofer process serves to the sandbox's kernel. An
// environment value is in the OCI spec's process.env, which runsc reads from the ramfs
// config.json and also keeps in its own state file under its root (Root, on /run, a tmpfs).
const SecretsRoot = "/run/nextgen/secrets"

// SecretFile is one file to deliver: Dest is its path inside the sandbox. With Dir, Dest is a
// directory and each of Fields is one file in it, named as the field; otherwise the one
// field's value is the file.
type SecretFile struct {
	Dest   string
	Dir    bool
	Mode   os.FileMode // of each file: 0400, 0440 or 0444
	User   int64       // the files' owner; -1 is the user the sandbox's process runs as
	Fields []SecretField
}

// SecretField is one field's name and value.
type SecretField struct {
	Name  string
	Value []byte
}

// EnsureSecretsMount mounts the ramfs at SecretsRoot unless it is there.
func EnsureSecretsMount() error {
	if fs := mountType(SecretsRoot); fs == "ramfs" {
		return nil
	} else if fs != "" {
		return fmt.Errorf("%s is a %s mount, not the agent's ramfs", SecretsRoot, fs)
	}
	if err := os.MkdirAll(SecretsRoot, 0o700); err != nil {
		return err
	}
	if err := unix.Mount("ramfs", SecretsRoot, "ramfs", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC, "mode=0700"); err != nil {
		return fmt.Errorf("mounting a ramfs at %s for secrets: %v", SecretsRoot, err)
	}
	return nil
}

// mountType is the filesystem type mounted at exactly path, or "".
func mountType(path string) string {
	b, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		return ""
	}
	fs := ""
	for _, l := range strings.Split(string(b), "\n") {
		left, right, ok := strings.Cut(l, " - ")
		f := strings.Fields(left)
		if !ok || len(f) < 5 || f[4] != path {
			continue
		}
		if r := strings.Fields(right); len(r) > 0 {
			fs = r[0] // the last mount at the path is the one seen
		}
	}
	return fs
}

// SecretsDir is an execution's directory in the ramfs.
func SecretsDir(id string) string { return filepath.Join(SecretsRoot, id) }

// RemoveSecrets removes an execution's directory in the ramfs, and with it every value the
// node held for it. An execution that had none is not an error.
func RemoveSecrets(id string) error {
	if id == "" || strings.ContainsAny(id, "/.") {
		return nil
	}
	return os.RemoveAll(SecretsDir(id))
}

// SecretDirs lists the executions that have a directory in the ramfs.
func SecretDirs() []string {
	es, err := os.ReadDir(SecretsRoot)
	if err != nil {
		return nil
	}
	var ids []string
	for _, e := range es {
		ids = append(ids, e.Name())
	}
	return ids
}

// WriteSecrets writes an execution's secret files into its ramfs directory and returns the
// read-only binds that put them in the sandbox. uid and gid are the sandbox process's, the
// default owner. It refuses to write anywhere but the ramfs, so a failed mount can never put
// a value on disk.
func WriteSecrets(id string, uid, gid int, files []SecretFile) ([]Bind, error) {
	if fs := mountType(SecretsRoot); fs != "ramfs" {
		return nil, fmt.Errorf("%s is not the agent's ramfs; no secret is written", SecretsRoot)
	}
	dir := SecretsDir(id)
	if err := os.MkdirAll(filepath.Join(dir, "files"), 0o711); err != nil {
		return nil, err
	}
	// The execution's directory is reached only through the binds: 0711 lets the gofer
	// traverse it under any user, and the files' own owner and mode decide who reads them.
	if err := os.Chmod(dir, 0o711); err != nil {
		return nil, err
	}
	var binds []Bind
	for i, f := range files {
		owner := uid
		if f.User >= 0 {
			owner = int(f.User)
		}
		src := filepath.Join(dir, "files", strconv.Itoa(i))
		write := func(p string, b []byte) error {
			w, err := os.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
			if err != nil {
				return err
			}
			if _, err := w.Write(b); err != nil {
				w.Close()
				return err
			}
			if err := w.Chown(owner, gid); err != nil {
				w.Close()
				return err
			}
			if err := w.Chmod(f.Mode); err != nil {
				w.Close()
				return err
			}
			return w.Close()
		}
		if !f.Dir {
			if len(f.Fields) != 1 {
				return nil, fmt.Errorf("a secret file holds one field, not %d", len(f.Fields))
			}
			if err := write(src, f.Fields[0].Value); err != nil {
				return nil, errors.New("writing a secret file: " + pathErr(err))
			}
		} else {
			if err := os.Mkdir(src, 0o700); err != nil {
				return nil, err
			}
			for _, fd := range f.Fields {
				if fd.Name == "" || strings.ContainsAny(fd.Name, "/\x00") || fd.Name == "." || fd.Name == ".." {
					return nil, fmt.Errorf("field %q cannot be a file's name", fd.Name)
				}
				if err := write(filepath.Join(src, fd.Name), fd.Value); err != nil {
					return nil, errors.New("writing a secret file: " + pathErr(err))
				}
			}
			// A directory needs search where its files need read.
			if err := os.Chown(src, owner, gid); err != nil {
				return nil, err
			}
			if err := os.Chmod(src, f.Mode|(f.Mode&0o444)>>2); err != nil {
				return nil, err
			}
		}
		binds = append(binds, Bind{Source: src, Dest: f.Dest})
	}
	return binds, nil
}

// pathErr is an error's text. An os error names a path and an operation, never file content.
func pathErr(err error) string { return err.Error() }

// SpecUserAs is the user the process will run as: the workload's user when set
// (nodeproto.Assignment.User), else the image's, from the bundle's config.json.
func SpecUserAs(bundle, user string) (uid, gid int, err error) {
	if u, g, ok := nodeproto.ParseUser(user); ok {
		return u, g, nil
	}
	return SpecUser(bundle)
}

// SpecUser reads the user the bundle's process runs as, from its config.json.
func SpecUser(bundle string) (uid, gid int, err error) {
	b, err := os.ReadFile(filepath.Join(bundle, "config.json"))
	if err != nil {
		return 0, 0, err
	}
	var cfg struct {
		Process struct {
			User struct {
				UID int `json:"uid"`
				GID int `json:"gid"`
			} `json:"user"`
		} `json:"process"`
	}
	if err := json.Unmarshal(b, &cfg); err != nil {
		return 0, 0, err
	}
	return cfg.Process.User.UID, cfg.Process.User.GID, nil
}
