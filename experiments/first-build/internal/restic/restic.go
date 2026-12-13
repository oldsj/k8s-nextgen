// Package restic runs the restic backup tool for the build (plans/lose-the-machine.md,
// decision 2 and slice L0b). Nothing else in the build runs restic.
//
// What restic is given, and how:
//   - The repository's address with the target's credential, and the repository's key, each go
//     down a pipe of their own that the child inherits as a file descriptor. restic is pointed at
//     them by RESTIC_REPOSITORY_FILE and RESTIC_PASSWORD_FILE, which name /dev/fd/3 and
//     /dev/fd/4. So no secret is in the child's arguments (the process list), in its environment
//     (another process of the same user, or root, reads that), or in a file. Each pipe holds its
//     value once and is closed; nothing is written to disk.
//   - The child's environment is built here, not inherited: HOME, TMPDIR, the two names above, a
//     cache directory and a certificate file if given. A RESTIC_ setting in the caller's own
//     environment does not reach it.
//   - Tags, a host name and paths are arguments. They are not secret.
//
// What comes back: restic's JSON on standard output is read; its standard error is read only to
// tell failures apart and is never repeated. A failure is an *Error, whose message is one line of
// fixed words: no file name, no contents, no address, no credential.
package restic

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// MinVersion is the lowest restic this build runs: the one Ubuntu 24.04 ships (0.16.4). The
// flags and the JSON read here were tried on 0.16.4 and 0.19.1.
const MinVersion = "0.16.4"

// Tool is one restic binary, found and checked.
type Tool struct {
	Path    string
	Version string
}

// Find finds restic: path if given, else restic on PATH. It runs `restic version` and refuses a
// binary older than MinVersion.
func Find(path string) (*Tool, error) {
	if path == "" {
		p, err := exec.LookPath("restic")
		if err != nil {
			return nil, &Error{Op: "find", Kind: KindNoTool}
		}
		path = p
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, path, "version").Output()
	if err != nil {
		return nil, &Error{Op: "find", Kind: KindNoTool}
	}
	v, ok := parseVersion(string(out))
	if !ok {
		return nil, &Error{Op: "find", Kind: KindNoTool}
	}
	if !atLeast(v, MinVersion) {
		return nil, &Error{Op: "find", Kind: KindOldTool, Detail: v}
	}
	return &Tool{Path: path, Version: v}, nil
}

// parseVersion reads "restic 0.16.4 compiled with go1.21.6 on linux/amd64".
func parseVersion(s string) (string, bool) {
	f := strings.Fields(s)
	if len(f) < 2 || f[0] != "restic" {
		return "", false
	}
	v := strings.TrimPrefix(f[1], "v")
	if _, ok := versionParts(v); !ok {
		return "", false
	}
	return v, true
}

func versionParts(v string) ([3]int, bool) {
	var out [3]int
	v, _, _ = strings.Cut(v, "-")
	p := strings.Split(v, ".")
	if len(p) != 3 {
		return out, false
	}
	for i, s := range p {
		n, err := strconv.Atoi(s)
		if err != nil {
			return out, false
		}
		out[i] = n
	}
	return out, true
}

func atLeast(v, floor string) bool {
	a, _ := versionParts(v)
	b, _ := versionParts(floor)
	for i := range a {
		if a[i] != b[i] {
			return a[i] > b[i]
		}
	}
	return true
}

// Repo is one repository and what opens it. None of it is printed.
type Repo struct {
	// Address is the repository's address at a REST server: https://host[:port]/path. http is
	// taken only for a loopback host, for a test. It holds no credential.
	Address string
	// Username and Password are the target's credential.
	Username, Password string
	// Key is the repository's key (internal/secrets, BackupRepoKey or BackupStoreKey). restic is
	// given it as hex.
	Key []byte
	// CACert is a file of the certificate authority that signed the target's certificate, for a
	// target with a private one. Empty: the system's.
	CACert string
	// CacheDir is restic's cache. Empty: restic's default under HOME. The cache holds the
	// repository's files as they are at the target, encrypted.
	CacheDir string
}

// Client runs restic against one repository.
type Client struct {
	Tool *Tool
	Repo Repo
	// Host is the host name restic writes in each backup. It is fixed, not the machine's, so a
	// fresh machine finds the earlier backups as parents. Empty: "nextgen".
	Host string

	dir string // the child's working directory, for one run
	utc bool   // the child runs with TZ=UTC, for one run (BackupAt)
}

// location is the repository's location as restic reads it, with the credential: it goes down
// a pipe, never into an argument or the environment.
func (c *Client) location() (string, error) {
	u, err := url.Parse(c.Repo.Address)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return "", &Error{Op: "open", Kind: KindAddress}
	}
	switch u.Scheme {
	case "https":
	case "http":
		ip := net.ParseIP(u.Hostname())
		if u.Hostname() != "localhost" && (ip == nil || !ip.IsLoopback()) {
			return "", &Error{Op: "open", Kind: KindAddress}
		}
	default:
		return "", &Error{Op: "open", Kind: KindAddress}
	}
	if c.Repo.Username != "" {
		u.User = url.UserPassword(c.Repo.Username, c.Repo.Password)
	}
	return "rest:" + u.String(), nil
}

// reach opens one TCP connection to the target and closes it, before restic runs. restic 0.17
// and later retry a refused connection for minutes, and every version waits without end on a
// target that accepts and never answers; so a target that refuses or has no route is told
// here, at once, and a run that then outlasts its time is a silent target (KindTimeout).
func (c *Client) reach(ctx context.Context) error {
	u, err := url.Parse(c.Repo.Address)
	if err != nil {
		return &Error{Kind: KindAddress}
	}
	port := u.Port()
	if port == "" {
		port = map[string]string{"https": "443", "http": "80"}[u.Scheme]
	}
	d := net.Dialer{Timeout: 10 * time.Second}
	conn, err := d.DialContext(ctx, "tcp", net.JoinHostPort(u.Hostname(), port))
	if err != nil {
		if ctx.Err() != nil {
			return &Error{Kind: KindTimeout}
		}
		return &Error{Kind: KindUnreachable}
	}
	conn.Close()
	return nil
}

// result is one run of restic.
type result struct {
	exit   int
	stderr []byte // the tail, for classify only
}

// stderrTail keeps the last part of restic's standard error. A run that retries writes a line
// for every retry; the failure's own words are at the end.
const stderrTail = 64 << 10

type tailBuffer struct{ b []byte }

func (t *tailBuffer) Write(p []byte) (int, error) {
	t.b = append(t.b, p...)
	if len(t.b) > stderrTail {
		t.b = append(t.b[:0], t.b[len(t.b)-stderrTail:]...)
	}
	return len(p), nil
}

// run runs restic with args. Each line of standard output goes to line, if given. ctx bounds
// the run: restic waits without end on a target that accepts a connection and never answers.
func (c *Client) run(ctx context.Context, op string, line func([]byte), args ...string) (result, error) {
	if c.Tool == nil {
		return result{}, &Error{Op: op, Kind: KindNoTool}
	}
	if len(c.Repo.Key) == 0 {
		return result{}, &Error{Op: op, Kind: KindNoKey}
	}
	loc, err := c.location()
	if err != nil {
		err.(*Error).Op = op
		return result{}, err
	}
	if err := c.reach(ctx); err != nil {
		err.(*Error).Op = op
		return result{}, err
	}
	repoR, repoW, err := os.Pipe()
	if err != nil {
		return result{}, &Error{Op: op, Kind: KindOther}
	}
	keyR, keyW, err := os.Pipe()
	if err != nil {
		repoR.Close()
		repoW.Close()
		return result{}, &Error{Op: op, Kind: KindOther}
	}
	cmd := exec.CommandContext(ctx, c.Tool.Path, args...)
	cmd.ExtraFiles = []*os.File{repoR, keyR} // fd 3 and fd 4 in the child
	cmd.SysProcAttr = sysProcAttr()          // Linux: killed with the process that started it
	cmd.Dir = c.dir
	env := []string{
		"RESTIC_REPOSITORY_FILE=/dev/fd/3",
		"RESTIC_PASSWORD_FILE=/dev/fd/4",
		"RESTIC_PROGRESS_FPS=0.2",
	}
	for _, k := range []string{"HOME", "TMPDIR"} {
		if v, ok := os.LookupEnv(k); ok {
			env = append(env, k+"="+v)
		}
	}
	if c.Repo.CacheDir != "" {
		env = append(env, "RESTIC_CACHE_DIR="+c.Repo.CacheDir)
	}
	if c.Repo.CACert != "" {
		env = append(env, "RESTIC_CACERT="+c.Repo.CACert)
	}
	if c.utc {
		env = append(env, "TZ=UTC")
	}
	cmd.Env = env
	cmd.Stdin = nil
	var tail tailBuffer
	cmd.Stderr = &tail
	out, err := cmd.StdoutPipe()
	if err != nil {
		closeAll(repoR, repoW, keyR, keyW)
		return result{}, &Error{Op: op, Kind: KindOther}
	}
	// A killed restic leaves no child behind: it is killed, then waited for.
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGKILL) }
	cmd.WaitDelay = 10 * time.Second
	if err := cmd.Start(); err != nil {
		closeAll(repoR, repoW, keyR, keyW)
		return result{}, &Error{Op: op, Kind: KindNoTool}
	}
	repoR.Close()
	keyR.Close()
	// Each value goes down its pipe once; both are far smaller than a pipe's buffer.
	hexKey := make([]byte, 2*len(c.Repo.Key))
	const digits = "0123456789abcdef"
	for i, b := range c.Repo.Key {
		hexKey[2*i], hexKey[2*i+1] = digits[b>>4], digits[b&15]
	}
	go func() { repoW.Write([]byte(loc)); repoW.Close() }()
	go func() { keyW.Write(hexKey); keyW.Close(); clear(hexKey) }()
	sc := bufio.NewScanner(out)
	sc.Buffer(make([]byte, 0, 64<<10), 64<<20)
	for sc.Scan() {
		if line != nil {
			line(sc.Bytes())
		}
	}
	io.Copy(io.Discard, out)
	werr := cmd.Wait()
	r := result{stderr: tail.b}
	if ctx.Err() != nil {
		return r, &Error{Op: op, Kind: KindTimeout}
	}
	if werr != nil {
		var ee *exec.ExitError
		if errors.As(werr, &ee) {
			r.exit = ee.ExitCode()
		} else {
			r.exit = -1
		}
		return r, &Error{Op: op, Kind: classify(r.exit, r.stderr), Exit: r.exit, HTTP: httpStatus(r.stderr)}
	}
	return r, nil
}

func closeAll(fs ...*os.File) {
	for _, f := range fs {
		f.Close()
	}
}

// Ensure makes the repository if it is not there. made says it was made by this call. A
// repository that is there and does not open under the key is KindWrongKey: nothing is made.
func (c *Client) Ensure(ctx context.Context) (made bool, err error) {
	_, err = c.run(ctx, "open", nil, "cat", "config")
	if err == nil {
		return false, nil
	}
	if e := (*Error)(nil); !errors.As(err, &e) || e.Kind != KindNoRepo {
		return false, err
	}
	_, err = c.run(ctx, "init", nil, "init")
	if err == nil {
		return true, nil
	}
	if e := (*Error)(nil); errors.As(err, &e) && e.Kind == KindExists {
		// Made by another run since: it must open under this key.
		_, err = c.run(ctx, "open", nil, "cat", "config")
		return false, err
	}
	return false, err
}

// Summary is what restic says of one backup.
type Summary struct {
	ID              string  `json:"snapshot_id"`
	FilesNew        int64   `json:"files_new"`
	FilesChanged    int64   `json:"files_changed"`
	FilesUnmodified int64   `json:"files_unmodified"`
	BytesAdded      int64   `json:"data_added"` // before compression: what had to be sent
	BytesProcessed  int64   `json:"total_bytes_processed"`
	Seconds         float64 `json:"total_duration"`
}

// Backup backs up the directory dir with tags. It runs restic in dir and backs up ".", so
// the backup holds dir's contents at its top and restores the same way. A run that ends well
// and names no backup is an error, as is a run that could not read every file (restic's exit
// 3): that backup is made but incomplete, and its summary is returned with the error.
func (c *Client) Backup(ctx context.Context, dir string, tags []string) (Summary, error) {
	return c.BackupAt(ctx, dir, tags, time.Time{})
}

// BackupTimeLayout is how a backup's time is given to restic (`restic backup --time`): restic
// reads it in its own local time with the layout "2006-01-02 15:04:05", and takes a fraction of
// a second after the seconds, as Go's time.Parse does; the child is run with TZ=UTC, so the time
// is given in UTC.
const BackupTimeLayout = "2006-01-02 15:04:05.000000000"

// BackupAt is Backup with the backup's time given: restic records at as the backup's time, and
// lists it so, in place of the time it starts. A zero at leaves the time to restic. The volume's
// backup gives the instant its data is from (internal/agent/agent, RunBackup), so the time a
// backup is listed at, recorded at and restored to is never later than its data.
func (c *Client) BackupAt(ctx context.Context, dir string, tags []string, at time.Time) (Summary, error) {
	fi, err := os.Stat(dir)
	if err != nil || !fi.IsDir() {
		return Summary{}, &Error{Op: "backup", Kind: KindNoDir}
	}
	host := c.Host
	if host == "" {
		host = "nextgen"
	}
	args := []string{"backup", "--json", "--host", host, "--one-file-system"}
	cc := *c
	if !at.IsZero() {
		args = append(args, "--time", at.UTC().Format(BackupTimeLayout))
		cc.utc = true
	}
	for _, t := range tags {
		if t == "" || strings.ContainsAny(t, ",\n") {
			return Summary{}, &Error{Op: "backup", Kind: KindBadTag}
		}
		args = append(args, "--tag", t)
	}
	args = append(args, ".")
	var sum Summary
	var seen bool
	_, err = cc.runIn(ctx, dir, "backup", func(b []byte) {
		var m struct {
			Type string `json:"message_type"`
		}
		if json.Unmarshal(b, &m) == nil && m.Type == "summary" && json.Unmarshal(b, &sum) == nil {
			seen = true
		}
	}, args...)
	if err != nil {
		if e := (*Error)(nil); errors.As(err, &e) && e.Exit == 3 && seen && sum.ID != "" {
			e.Kind = KindIncomplete
			return sum, e
		}
		return Summary{}, err
	}
	if !seen || sum.ID == "" {
		return Summary{}, &Error{Op: "backup", Kind: KindNoSummary}
	}
	return sum, nil
}

// runIn is run with the child's working directory set.
func (c *Client) runIn(ctx context.Context, dir, op string, line func([]byte), args ...string) (result, error) {
	cc := *c
	cc.dir = dir
	return cc.run(ctx, op, line, args...)
}

// Snapshot is one backup in the repository.
type Snapshot struct {
	ID   string    `json:"id"`
	Time time.Time `json:"time"`
	Host string    `json:"hostname"`
	Tags []string  `json:"tags"`
	// Summary is what restic 0.17 and later keep with each backup; nil from 0.16 (Size reads
	// it then).
	Summary *SnapshotSummary `json:"summary,omitempty"`
}

// Snapshots lists the repository's backups, oldest first.
func (c *Client) Snapshots(ctx context.Context) ([]Snapshot, error) {
	var buf bytes.Buffer
	_, err := c.run(ctx, "list", func(b []byte) { buf.Write(b); buf.WriteByte('\n') }, "snapshots", "--json")
	if err != nil {
		return nil, err
	}
	var out []Snapshot
	if err := json.Unmarshal(buf.Bytes(), &out); err != nil {
		return nil, &Error{Op: "list", Kind: KindNoSummary}
	}
	return out, nil
}

// Restore restores the backup id into dir, which must be empty or not yet there, and has restic
// check every file it wrote against the backup. Owners are restored when restic runs as root.
func (c *Client) Restore(ctx context.Context, id, dir string) error {
	if !hexID(id) {
		return &Error{Op: "restore", Kind: KindBadID}
	}
	if ents, err := os.ReadDir(dir); err == nil && len(ents) > 0 {
		return &Error{Op: "restore", Kind: KindNotEmpty}
	} else if err != nil && !errors.Is(err, os.ErrNotExist) {
		return &Error{Op: "restore", Kind: KindNoDir}
	}
	_, err := c.run(ctx, "restore", nil, "restore", id, "--target", dir, "--verify")
	return err
}

func hexID(s string) bool {
	if len(s) < 8 || len(s) > 64 {
		return false
	}
	for _, r := range s {
		if !(r >= '0' && r <= '9' || r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}

// Unlock removes stale locks: those of a run that is gone. A REST server in append-only mode
// allows it.
func (c *Client) Unlock(ctx context.Context) error {
	_, err := c.run(ctx, "unlock", nil, "unlock")
	return err
}

// Forget forgets every backup but the newest keep and prunes what no backup uses. It needs a
// credential that may delete: under the cluster's own, an append-only target refuses it, and
// restic gives up after about a minute of retries.
func (c *Client) Forget(ctx context.Context, keep int) error {
	if keep < 1 {
		return &Error{Op: "forget", Kind: KindBadKeep}
	}
	_, err := c.run(ctx, "forget", nil, "forget", "--keep-last", strconv.Itoa(keep), "--group-by", "", "--prune")
	return err
}
