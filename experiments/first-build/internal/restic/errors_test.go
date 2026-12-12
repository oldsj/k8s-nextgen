package restic

import (
	"strings"
	"testing"
)

// The standard error of real runs of restic 0.16.4 (the version Ubuntu 24.04 ships) and 0.19.1
// against rest-server 0.15.0, the address's host and path shortened. The diagnosis rests on
// telling these apart, and a wrong key must never read as anything else.
func TestClassify(t *testing.T) {
	cases := []struct {
		exit   int
		stderr string
		want   Kind
	}{
		{1, "Fatal: wrong password or no key found\n", KindWrongKey},
		{12, `{"message_type":"exit_error","code":12,"message":"Fatal: wrong password or no key found"}`, KindWrongKey},
		{1, "Fatal: unable to open config file: <config/> does not exist\nIs there a repository at the following location?\nrest:http://node:***@h/node/v/\n", KindNoRepo},
		{10, `{"message_type":"exit_error","code":10,"message":"Fatal: repository does not exist: unable to open config file: <config/> does not exist\nIs there a repository at the following location?"}`, KindNoRepo},
		{1, "Fatal: unable to open config file: unexpected HTTP response (401): 401 Unauthorized\nIs there a repository at the following location?\n", KindCredential},
		{1, "Fatal: unable to open config file: Head \"http://node:***@h/node/v/config\": dial tcp 127.0.0.1:18439: connect: connection refused\nIs there a repository at the following location?\n", KindUnreachable},
		{1, "Save(<data/fea0d940fc>) returned error, retrying after 645ms: server response unexpected: 507 Insufficient Storage (507)\nFatal: unable to save snapshot: server response unexpected: 507 Insufficient Storage (507)\n", KindFull},
		{1, "Remove(<snapshot/c8aa21b724>) returned error, retrying after 261ms: blob not removed, server response: 403 Forbidden (403)\nunable to remove <snapshot/c8aa21b724> from the repository\nblob not removed, server response: 403 Forbidden (403)\n", KindRefused},
		{1, "Fatal: create repository at rest:http://node:***@h/node/v/ failed: config file already exists\n", KindExists},
		// A retry line that names a refused connection, before a fatal line of another cause, is
		// not read.
		{1, "Load(<lock/1>) returned error, retrying: dial tcp: connect: connection refused\nFatal: wrong password or no key found\n", KindWrongKey},
	}
	for _, c := range cases {
		if got := classify(c.exit, []byte(c.stderr)); got != c.want {
			t.Errorf("exit %d %q: kind %d, want %d", c.exit, c.stderr, got, c.want)
		}
		e := &Error{Op: "open", Kind: classify(c.exit, []byte(c.stderr)), Exit: c.exit, HTTP: httpStatus([]byte(c.stderr))}
		if m := e.Error(); strings.ContainsAny(m, "\n") || strings.Contains(m, "rest:") || strings.Contains(m, "<") {
			t.Errorf("the line %q holds more than fixed words", m)
		}
	}
}
