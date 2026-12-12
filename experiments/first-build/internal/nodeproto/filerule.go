package nodeproto

import (
	"fmt"
	"path"
	"strings"
)

// The rules for a workload's declared files (plans/home-cluster.md, 1.2). Plan applies them
// in the control plane, each refusal naming its field, and the node applies them again before
// anything of the instance is made, as it does for secrets: both call the functions here.

// MaxFiles and MaxFilesBytes bound one workload's files: how many, and their content in all
// once decoded. MaxFilePath bounds one path.
const (
	MaxFiles      = 64
	MaxFilesBytes = 512 << 10
	MaxFilePath   = 255
)

// AssignBudget is how large a node's assignment set may encode to: one frame, less room for
// the session and version numbers Send adds. Every declared file of every instance on a node
// travels in that one set, as base64, so a node carries about 3 MiB of declared files in all:
// about five workloads at MaxFilesBytes. The control plane withholds the files of the
// instances that do not fit (R0115), and plan warns of it (admission/files.go).
const AssignBudget = MaxFrame - 64<<10

// placesOfTheCluster are paths a declared file never lands at or below: the sandbox's kernel
// interfaces, which runsc serves itself, and the files the node writes for every instance
// (the hosts table and the resolver). The secrets' place is checked beside them.
var placesOfTheCluster = []string{"/proc", "/sys", "/dev", "/etc/hosts", "/etc/resolv.conf"}

// CheckFilePath checks where a declared file lands: an absolute, clean path of at most
// MaxFilePath bytes, with no "." or ".." component and no control character, not "/", and
// neither at nor below a place the cluster fills itself, nor at, below or above the secrets'
// place.
func CheckFilePath(p string) error {
	switch {
	case p == "":
		return fmt.Errorf("a file needs a path")
	case len(p) > MaxFilePath:
		return fmt.Errorf("the path is %d bytes; a file's path is at most %d", len(p), MaxFilePath)
	case strings.IndexFunc(p, func(r rune) bool { return r < 0x20 || r == 0x7f }) >= 0:
		return fmt.Errorf("the path holds a control character")
	case !strings.HasPrefix(p, "/") || path.Clean(p) != p:
		return fmt.Errorf("path %q is not an absolute path in its plain form (no \"..\", \".\", \"//\" or trailing \"/\")", p)
	case p == "/":
		return fmt.Errorf("path / is the sandbox's root directory, not a file")
	}
	for _, c := range placesOfTheCluster {
		if within(p, c) {
			return fmt.Errorf("path %s is at or below %s, which the node fills for every instance", p, c)
		}
	}
	secrets := strings.TrimSuffix(SecretPlace, "/")
	if within(p, secrets) || within(secrets, p) {
		return fmt.Errorf("path %s is at, below or above %s, the secrets' place", p, SecretPlace)
	}
	return nil
}

// within says whether p is dir or below it.
func within(p, dir string) bool {
	return p == dir || strings.HasPrefix(p, dir+"/")
}

// CheckFileMode checks a declared file's permission bits: read and execute bits only, as
// octal 0000 to 0555. A declared file is read-only in the sandbox, so its mode carries no
// write bit, and no set-id or sticky bit.
func CheckFileMode(mode int) error {
	if mode < 0 || mode&^0o555 != 0 {
		return fmt.Errorf("mode %#o has bits other than read and execute; a declared file is read-only (0444 by default, 0555 for a program)", mode)
	}
	return nil
}

// ParseFileMode reads a mode as written in a workload: "0" and three octal digits.
func ParseFileMode(s string) (int, error) {
	if len(s) != 4 || s[0] != '0' || strings.Trim(s[1:], "01234567") != "" {
		return 0, fmt.Errorf("mode %q is not 0 and three octal digits, such as 0444", s)
	}
	m := 0
	for _, c := range s[1:] {
		m = m*8 + int(c-'0')
	}
	return m, CheckFileMode(m)
}

// FileConflict says how path p meets other, a path where something else lands in the sandbox
// (a mount's directory, a secret's file or directory, another file), or "" when they do not
// meet. what names the other.
func FileConflict(p, other, what string) string {
	switch {
	case p == other:
		return fmt.Sprintf("path %s is %s's path", p, what)
	case within(p, other):
		return fmt.Sprintf("path %s is beneath %s at %s", p, what, other)
	case within(other, p):
		return fmt.Sprintf("path %s is above %s at %s, and a file holds no directory", p, what, other)
	}
	return ""
}

// CheckFiles checks one instance's files as the node receives them: each path and mode, the
// owner, the counts, and that no file meets another, a mount (mounts: each volume's path) or a
// secret (secrets: each secret file's path). It returns the path of the first file it refuses,
// with the reason, or "" and nil. A reason never holds a file's content.
func CheckFiles(fs []File, mounts, secrets []string) (string, error) {
	if len(fs) > MaxFiles {
		return "", fmt.Errorf("%d files; a workload declares at most %d", len(fs), MaxFiles)
	}
	total := 0
	for i, f := range fs {
		if err := CheckFilePath(f.Path); err != nil {
			return f.Path, err
		}
		if err := CheckFileMode(f.Mode); err != nil {
			return f.Path, err
		}
		if f.User < -1 || f.User > MaxSecretUser {
			return f.Path, fmt.Errorf("user %d is not a user id (0 to %d, or -1 for the process's own)", f.User, MaxSecretUser)
		}
		total += len(f.Content)
		for _, g := range fs[:i] {
			if c := FileConflict(f.Path, g.Path, "another file"); c != "" {
				return f.Path, fmt.Errorf("%s", c)
			}
		}
		for _, m := range mounts {
			if c := FileConflict(f.Path, m, "a volume's mount"); c != "" {
				return f.Path, fmt.Errorf("%s", c)
			}
		}
		for _, s := range secrets {
			if c := FileConflict(f.Path, s, "a secret"); c != "" {
				return f.Path, fmt.Errorf("%s", c)
			}
		}
	}
	if total > MaxFilesBytes {
		return "", fmt.Errorf("the files hold %d bytes in all; a workload's files hold at most %d", total, MaxFilesBytes)
	}
	return "", nil
}
