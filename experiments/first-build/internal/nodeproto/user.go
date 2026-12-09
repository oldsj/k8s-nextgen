package nodeproto

import (
	"strconv"
	"strings"
)

// ParseUser reads a workload's user, Assignment.User: "UID" or "UID:GID", decimal numbers
// from 0 to 2147483647. "UID" alone runs with the group of the same number. A user name, as
// in the image's passwd file, is not resolved: ok is false for it. "" is the image's own user,
// and ok is false.
func ParseUser(s string) (uid, gid int, ok bool) {
	u, g, two := strings.Cut(s, ":")
	if uid, ok = idNum(u); !ok {
		return 0, 0, false
	}
	if !two {
		return uid, uid, true
	}
	if gid, ok = idNum(g); !ok {
		return 0, 0, false
	}
	return uid, gid, true
}

func idNum(s string) (int, bool) {
	if s == "" || len(s) > 10 || strings.TrimLeft(s, "0123456789") != "" {
		return 0, false
	}
	n, err := strconv.ParseInt(s, 10, 64)
	return int(n), err == nil && n <= 2147483647
}
