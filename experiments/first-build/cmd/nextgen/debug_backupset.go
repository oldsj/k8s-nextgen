package main

// `nextgen debug backup-set` is the stand-in control plane of plans/release-13.md, slice T2: it
// drives the node's half of a backup set (the snapshots of a set at one instant) before the
// control plane's half, slice T1, is in the tree. It is a test tool, hidden from the usage line,
// and scripts/release-13.d/node.sh is its one user.
//
//   - `serve` takes a real agent's session at node protocol 17 on a loopback address. It sends
//     an Assign of the volumes and backup orders in DIR/assign.json, read again every 200 ms
//     and sent again, at the next version, whenever the file changes; it pings, and writes
//     each report's volumes and runs to DIR/report.json and each change of the runs as one
//     line of DIR/reports.jsonl. Each volume's repository key is made once, at random, and
//     kept in DIR/keys.
//   - `list` and `fetch` read a volume's backups at the target with the same key, as the
//     control plane's restore would: `list` prints them as JSON, and `fetch` restores one into
//     an empty folder.
//
// What it is not: no store, no admission, no backup-set declaration, no hold. The orders are
// what the script writes; a withdrawal is the order's absence from the next Assign, as the
// control plane's withdrawal is. It refuses nothing a real control plane would refuse.

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/restic"
)

const debugBackupSetUsage = "debug backup-set serve|list|fetch --dir D --target URL --credential FILE [serve: --listen 127.0.0.1:PORT] [list, fetch: --name N] [fetch: --id ID --to D] [--restic PATH]"

func init() {
	prev := modes["debug"]
	modes["debug"] = mode{prev.usage, func(args []string) int {
		if len(args) > 0 && args[0] == "backup-set" {
			return debugBackupSet(args[1:])
		}
		return prev.run(args)
	}}
}

// bsAssign is DIR/assign.json: the volumes the stand-in assigns, each with its backup order.
type bsAssign struct {
	Volumes []bsVolume `json:"volumes"`
}

type bsVolume struct {
	ID        ident.ID `json:"id"`
	Name      string   `json:"name"`
	SizeBytes int64    `json:"size_bytes"`
	// Run orders one backup run of the volume; zero is no order. Set makes the order part of a
	// backup set (protocol 17): volumes with one Set and one Run are one set's run.
	Run ident.ID `json:"run"`
	Set string   `json:"set"`
}

type bsFlags struct {
	dir, target, cred, listen, name, id, to, tool string
}

func debugBackupSet(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugBackupSetUsage)
		return exitError
	}
	cmd := args[0]
	fs := flag.NewFlagSet("debug backup-set "+cmd, flag.ContinueOnError)
	var f bsFlags
	fs.StringVar(&f.dir, "dir", "", "the stand-in's folder")
	fs.StringVar(&f.target, "target", "", "the REST server's base address: http://127.0.0.1:PORT/USER")
	fs.StringVar(&f.cred, "credential", "", "a file holding USER:PASSWORD for the target")
	fs.StringVar(&f.listen, "listen", "", "serve: the loopback address the agent dials")
	fs.StringVar(&f.name, "name", "", "list, fetch: the volume's name")
	fs.StringVar(&f.id, "id", "", "fetch: the backup's identifier")
	fs.StringVar(&f.to, "to", "", "fetch: an empty folder to restore into")
	fs.StringVar(&f.tool, "restic", "", "list, fetch: restic's path")
	if fs.Parse(args[1:]) != nil || fs.NArg() > 0 || f.dir == "" || f.target == "" || f.cred == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugBackupSetUsage)
		return exitError
	}
	user, pass, err := bsCredential(f.cred)
	if err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set:", err)
		return exitError
	}
	switch cmd {
	case "serve":
		if f.listen == "" {
			break
		}
		return bsServe(f, user, pass)
	case "list", "fetch":
		if f.name == "" || (cmd == "fetch" && (f.id == "" || f.to == "")) {
			break
		}
		return bsRead(cmd, f, user, pass)
	}
	fmt.Fprintln(os.Stderr, "usage: nextgen "+debugBackupSetUsage)
	return exitError
}

func bsCredential(file string) (string, string, error) {
	b, err := os.ReadFile(file)
	if err != nil {
		return "", "", err
	}
	u, p, ok := strings.Cut(strings.TrimSpace(string(b)), ":")
	if !ok || u == "" || p == "" {
		return "", "", errors.New("the credential file holds no USER:PASSWORD")
	}
	return u, p, nil
}

// bsRepo is a volume's repository at the target: TARGET/NAME with each "/" of the name a "-".
func bsRepo(target, name string) string {
	return strings.TrimSuffix(target, "/") + "/" + strings.ReplaceAll(name, "/", "-")
}

// bsKey is the volume's repository key, made at random at its first use and kept.
func bsKey(dir, name string) (string, error) {
	p := filepath.Join(dir, "keys", strings.ReplaceAll(name, "/", "-"))
	if b, err := os.ReadFile(p); err == nil {
		return strings.TrimSpace(string(b)), nil
	}
	k := make([]byte, 32)
	if _, err := rand.Read(k); err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return "", err
	}
	s := hex.EncodeToString(k)
	return s, os.WriteFile(p, []byte(s+"\n"), 0o600)
}

func bsWrite(path string, v any) {
	b, _ := json.MarshalIndent(v, "", "  ")
	tmp := path + ".tmp"
	if os.WriteFile(tmp, append(b, '\n'), 0o600) == nil {
		os.Rename(tmp, path)
	}
}

// bsStore is the stand-in's store identity, made once and kept.
func bsStore(dir string) string {
	p := filepath.Join(dir, "store")
	if b, err := os.ReadFile(p); err == nil {
		return strings.TrimSpace(string(b))
	}
	s := ident.New().String()
	os.WriteFile(p, []byte(s+"\n"), 0o600)
	return s
}

func bsServe(f bsFlags, user, pass string) int {
	host, _, err := net.SplitHostPort(f.listen)
	if err != nil || !nodeproto.LoopbackIP(host) {
		fmt.Fprintln(os.Stderr, "debug backup-set serve: --listen must be a loopback IP and a port")
		return exitError
	}
	if err := os.MkdirAll(f.dir, 0o700); err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set serve:", err)
		return exitError
	}
	s := &bsServer{f: f, user: user, pass: pass, store: bsStore(f.dir)}
	mux := http.NewServeMux()
	mux.HandleFunc(nodeproto.Path, s.connect)
	ln, err := net.Listen("tcp", f.listen)
	if err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set serve:", err)
		return exitError
	}
	s.logf("serving node sessions at http://%s%s; store %s", f.listen, nodeproto.Path, s.store)
	if err := http.Serve(ln, mux); err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set serve:", err)
	}
	return exitError
}

type bsServer struct {
	f          bsFlags
	user, pass string
	store      string
	mu         sync.Mutex
	n          uint64 // sessions opened
	lastRuns   string // the runs of the last report written to reports.jsonl
}

func (s *bsServer) logf(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "%s backup-set: %s\n", time.Now().UTC().Format("15:04:05.000"), fmt.Sprintf(format, a...))
}

// connect takes one agent session: hello, welcome, then Assigns from assign.json, pings, and
// the reports written down.
func (s *bsServer) connect(w http.ResponseWriter, r *http.Request) {
	c, err := nodeproto.Accept(w, r)
	if err != nil {
		return
	}
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(10 * time.Second))
	m, err := c.Recv()
	if err != nil || m.Hello == nil {
		s.logf("no hello: %v", err)
		return
	}
	h := m.Hello
	if err := nodeproto.VerifyProof(c.Nonce(), c.Binding(), h); err != nil {
		s.logf("hello's proof: %v", err)
		return
	}
	v, code, msg := nodeproto.Negotiate(h, 13)
	if code != "" {
		c.Send(nodeproto.Msg{Refused: &nodeproto.Refused{Code: code, Message: msg, RetryAfterMs: 2000}})
		s.logf("refused %s: %s %s", h.Node, code, msg)
		return
	}
	s.mu.Lock()
	s.n++
	sess := nodeproto.SessionNo{Term: 1, N: s.n}
	s.mu.Unlock()
	if err := c.Send(nodeproto.Msg{Welcome: &nodeproto.Welcome{Session: sess, PingMs: 2000, SilenceMs: 20000, ReconnectMs: 300,
		ReconnectCapMs: 2000, Protocol: v, ClusterVersion: 13}}); err != nil {
		return
	}
	s.logf("session %d: node %s, protocol %d, release %d", sess.N, h.Node, v, h.Release)
	c.SetReadDeadline(time.Time{})
	done := make(chan struct{})
	defer close(done)
	go s.sendLoop(c, sess, v, done)
	for {
		m, err := c.Recv()
		if err != nil {
			s.logf("session %d ended: %v", sess.N, err)
			return
		}
		if m.Report != nil {
			s.report(m.Report)
		}
	}
}

// sendLoop sends an Assign whenever assign.json changes, and a ping every two seconds.
func (s *bsServer) sendLoop(c *nodeproto.Conn, sess nodeproto.SessionNo, v int, done chan struct{}) {
	var last []byte
	var version, tick uint64
	ping := time.NewTicker(2 * time.Second)
	poll := time.NewTicker(200 * time.Millisecond)
	defer ping.Stop()
	defer poll.Stop()
	for first := true; ; first = false {
		if !first {
			select {
			case <-done:
				return
			case <-ping.C:
				tick++
				if c.Send(nodeproto.Msg{Ping: &nodeproto.Ping{Tick: tick}}) != nil {
					return
				}
				continue
			case <-poll.C:
			}
		}
		b, err := os.ReadFile(filepath.Join(s.f.dir, "assign.json"))
		if err != nil {
			b = []byte(`{"volumes":[]}`)
		}
		if version > 0 && string(b) == string(last) {
			continue
		}
		a, err := s.assign(b, sess, version+1, v)
		if err != nil {
			s.logf("assign.json: %v", err)
			last = b
			continue
		}
		if c.Send(nodeproto.Msg{Assign: a}) != nil {
			return
		}
		version, last = version+1, b
		var orders []string
		for _, x := range a.Volumes {
			if x.Backup != nil {
				o := x.Name + " run " + x.Backup.Run.String()
				if x.Backup.Set != nil {
					o += " set " + *x.Backup.Set
				}
				orders = append(orders, o)
			}
		}
		s.logf("session %d: assign %d: %d volumes, orders: %s", sess.N, version, len(a.Volumes), strings.Join(orders, "; "))
	}
}

func (s *bsServer) assign(b []byte, sess nodeproto.SessionNo, version uint64, v int) (*nodeproto.Assign, error) {
	var in bsAssign
	if err := json.Unmarshal(b, &in); err != nil {
		return nil, err
	}
	a := &nodeproto.Assign{Session: sess, Version: version, Instances: []nodeproto.Assignment{}, Gateways: []nodeproto.Gateway{},
		Volumes: []nodeproto.Volume{}, Certificates: []nodeproto.Certificate{}, SignIns: []nodeproto.SignIn{}}
	for _, x := range in.Volumes {
		vol := nodeproto.Volume{ID: x.ID, Name: x.Name, Class: "pinned", SizeBytes: x.SizeBytes, State: "active"}
		if !x.Run.IsZero() {
			key, err := bsKey(s.f.dir, x.Name)
			if err != nil {
				return nil, err
			}
			o := &nodeproto.BackupOrder{Run: x.Run, Store: s.store, KeyID: "k1",
				Repository: nodeproto.Repository{Address: bsRepo(s.f.target, x.Name), Username: s.user, Password: s.pass, Key: key}}
			if x.Set != "" && v >= nodeproto.SetSince {
				set := x.Set
				o.Set = &set
			}
			vol.Backup = o
		}
		a.Volumes = append(a.Volumes, vol)
	}
	return a, nil
}

// report writes the node's report down: report.json always, and a line of reports.jsonl when
// its runs changed.
func (s *bsServer) report(r *nodeproto.Report) {
	bsWrite(filepath.Join(s.f.dir, "report.json"), map[string]any{"volumes": r.Volumes, "backups": r.Backups})
	b, _ := json.Marshal(r.Backups)
	s.mu.Lock()
	defer s.mu.Unlock()
	if string(b) == s.lastRuns {
		return
	}
	s.lastRuns = string(b)
	line, _ := json.Marshal(map[string]any{"at": time.Now().UTC().Format(time.RFC3339Nano), "backups": r.Backups})
	fh, err := os.OpenFile(filepath.Join(s.f.dir, "reports.jsonl"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	fh.Write(append(line, '\n'))
	fh.Close()
	for _, x := range r.Backups {
		set := ""
		if x.Set != nil {
			set = " set " + *x.Set
		}
		s.logf("run %s volume %s%s: %s %s %s", x.Run, x.Volume, set, x.State, x.TakenAt, x.Error)
	}
}

// bsRead is list and fetch: a volume's backups at the target, read with its kept key.
func bsRead(cmd string, f bsFlags, user, pass string) int {
	key, err := bsKey(f.dir, f.name)
	if err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set:", err)
		return exitError
	}
	k, _ := hex.DecodeString(key)
	tool, err := restic.Find(f.tool)
	if err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set:", err)
		return exitError
	}
	c := &restic.Client{Tool: tool, Repo: restic.Repo{Address: bsRepo(f.target, f.name), Username: user, Password: pass, Key: k,
		CacheDir: filepath.Join(f.dir, "restic-cache")}}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	if cmd == "list" {
		ss, err := c.Snapshots(ctx)
		if err != nil {
			fmt.Fprintln(os.Stderr, "debug backup-set list:", err)
			return exitError
		}
		b, _ := json.MarshalIndent(ss, "", "  ")
		fmt.Println(string(b))
		return exitOK
	}
	if err := c.Restore(ctx, f.id, f.to); err != nil {
		fmt.Fprintln(os.Stderr, "debug backup-set fetch:", err)
		return exitError
	}
	fmt.Printf("fetched backup %s of %s into %s\n", f.id, f.name, f.to)
	return exitOK
}
