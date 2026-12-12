package restic

import (
	"bytes"
	"fmt"
	"regexp"
	"strconv"
)

// Kind is what went wrong, as far as restic's exit and words tell. The diagnosis of a backup
// that stopped rests on telling these apart (plans/lose-the-machine.md, L1).
type Kind int

const (
	KindOther       Kind = iota
	KindNoTool           // restic is not there or does not run
	KindOldTool          // restic older than MinVersion
	KindAddress          // the address is not one this package takes
	KindNoKey            // no repository key
	KindWrongKey         // the repository is there and the key does not open it
	KindNoRepo           // no repository at the address
	KindNoSnapshot       // no backup with that identifier
	KindCredential       // the target refused the credential (401)
	KindRefused          // the target refused the request (403): a delete under append-only
	KindFull             // the target is full (507)
	KindUnreachable      // no connection to the target
	KindTLS              // the target's certificate did not verify
	KindTimeout          // the run did not finish in the time given and was stopped
	KindLocked           // the repository is locked by another run
	KindExists           // init: a repository is there already
	KindIncomplete       // backup: made, but some files could not be read
	KindNoSummary        // restic ended well and its output did not say what it did
	KindNoDir            // the directory to back up or restore into is not one
	KindNotEmpty         // the directory to restore into holds something
	KindBadID            // not a backup identifier
	KindBadTag           // a tag restic would split or that is empty
	KindBadKeep          // forget: keep under one
)

var words = map[Kind]string{
	KindOther:       "restic failed",
	KindNoTool:      "restic is not installed, or does not run",
	KindOldTool:     "restic is older than " + MinVersion + ", the lowest this build runs",
	KindAddress:     "the target's address must be https://host/path (http only to this machine) and carry no credential of its own",
	KindNoKey:       "no repository key was given",
	KindWrongKey:    "the repository is there and does not open under this key: a wrong key",
	KindNoRepo:      "the target holds no repository at this address",
	KindNoSnapshot:  "the repository holds no backup with that identifier",
	KindCredential:  "the target refused the credential (HTTP 401)",
	KindRefused:     "the target refused the request (HTTP 403): a delete under a credential that may not delete, or a repository outside the credential's own",
	KindFull:        "the target is full (HTTP 507): it takes nothing more",
	KindUnreachable: "the target could not be reached (connection refused or reset, no route, or no such host)",
	KindTLS:         "the target's certificate did not verify",
	KindTimeout:     "restic did not finish in the time given and was stopped: the target may be silent",
	KindLocked:      "the repository is locked by another run",
	KindExists:      "a repository is there already",
	KindIncomplete:  "the backup was made, but some files could not be read: it is incomplete",
	KindNoSummary:   "restic ended well and did not say what it made: not counted",
	KindNoDir:       "the directory is not there, or is not a directory",
	KindNotEmpty:    "the directory to restore into is not empty",
	KindBadID:       "not a backup identifier",
	KindBadTag:      "a tag is empty or holds a comma or a line break",
	KindBadKeep:     "keep must be at least 1",
}

// Error is a failure of one operation. Its message is one line of fixed words, an exit code
// and an HTTP status: never restic's own text, which can name a file or the address.
type Error struct {
	Op     string // open, init, backup, list, restore, unlock, forget, find
	Kind   Kind
	Exit   int    // restic's exit code, 0 if it did not run or end
	HTTP   int    // an HTTP status restic named, 0 if none
	Detail string // KindOldTool: the version found. Nothing secret ever goes here.
}

func (e *Error) Error() string {
	s := "restic " + e.Op + ": " + words[e.Kind]
	if e.Kind == KindOldTool && e.Detail != "" {
		s += " (found " + e.Detail + ")"
	}
	if e.Kind == KindOther {
		if e.HTTP != 0 {
			s += fmt.Sprintf(", HTTP %d", e.HTTP)
		}
		s += fmt.Sprintf(" (exit %d)", e.Exit)
	}
	return s
}

// fatal is the part of restic's standard error that says why it stopped: from the last
// "Fatal: " on (restic 0.16 prints it as a line, 0.17 and later inside a JSON object). The
// retry lines before it are not read.
func fatal(stderr []byte) []byte {
	if i := bytes.LastIndex(stderr, []byte("Fatal: ")); i >= 0 {
		return stderr[i:]
	}
	return stderr
}

// classify tells failures apart by restic's exit code (0.17 and later give 10, 11 and 12) and
// by the words of its fatal line (0.16 gives 1 for all of them). The order matters: a refused
// connection and a refused credential are both followed by "Is there a repository at the
// following location?", so the missing repository is matched last, by its own words.
func classify(exit int, stderr []byte) Kind {
	f := fatal(stderr)
	has := func(s ...string) bool {
		for _, x := range s {
			if bytes.Contains(f, []byte(x)) {
				return true
			}
		}
		return false
	}
	switch {
	case exit == 12 || has("wrong password or no key found"):
		return KindWrongKey
	case exit == 11 || has("repository is already locked", "unable to create lock"):
		return KindLocked
	case has("401 Unauthorized", "(401)"):
		return KindCredential
	case has("507 Insufficient Storage", "(507)"):
		return KindFull
	case has("403 Forbidden", "(403)"):
		return KindRefused
	case has("config file already exists"):
		return KindExists
	case has("x509:", "tls: ", "certificate signed by unknown authority"):
		return KindTLS
	case has("connection refused", "connection reset", "no such host", "network is unreachable", "no route to host", "i/o timeout", "server misbehaving"):
		return KindUnreachable
	case exit == 10 || has("<config/> does not exist", "repository does not exist"):
		return KindNoRepo
	case has("no matching ID found", "failed to find snapshot"):
		return KindNoSnapshot
	}
	return KindOther
}

var statusRE = regexp.MustCompile(`\((\d{3})\)`)

func httpStatus(stderr []byte) int {
	m := statusRE.FindAllSubmatch(fatal(stderr), -1)
	if len(m) == 0 {
		return 0
	}
	n, _ := strconv.Atoi(string(m[len(m)-1][1]))
	return n
}
