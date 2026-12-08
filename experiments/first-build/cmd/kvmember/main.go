// Command kvmember is TEST SCAFFOLDING for stage 1a: one store member with
// a key-value applier, served over HTTP on 127.0.0.1, and the clients that
// scripts/stage1a.sh drives. It is deleted when stage 1's applier exists.
//
//	kvmember run --dir D [--snapshot-every N] [--checkpoint-every 1s]
//	             [--checkpoint-step B] [--checkpoint-restart B] [--checkpoint-cap B] [--checkpoint-sync=true]
//	kvmember propose --dir D --n 200 --rate 100 --prefix p --out FILE
//	kvmember check --dir D FILE...
//	kvmember send --dir D PAYLOAD
//	kvmember subscribe --dir D [--from 1]
//	kvmember snapshot --dir D
//	kvmember status --dir D
//
// Payloads are text: "put KEY VALUE", "reject KEY" (writes a row, then
// breaks the primary key), "panic", and "check KEY..." (reads the keys back
// through the log).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	cmd, args := os.Args[1], os.Args[2:]
	var err error
	switch cmd {
	case "run":
		err = run(args)
	case "propose":
		err = propose(args)
	case "check":
		err = check(args)
	case "send":
		err = send(args)
	case "subscribe":
		err = subscribe(args)
	case "snapshot":
		err = snapshot(args)
	case "status":
		err = status(args)
	default:
		usage()
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "kvmember %s: %v\n", cmd, err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: kvmember run|propose|check|send|subscribe|snapshot|status --dir DIR ...")
	os.Exit(2)
}

// kv is the test applier: one table of keys, each row counting how many
// times its key was put, so a test can see an entry applied twice.
type kv struct{}

func (kv) Apply(tx member.Tx, index uint64, payload []byte) ([]byte, error) {
	f := strings.Fields(string(payload))
	if len(f) == 0 {
		return nil, errors.New("empty payload")
	}
	switch f[0] {
	case "put", "reject":
		if len(f) < 2 {
			return nil, errors.New(f[0] + " needs a key")
		}
		if err := tx.Exec(`CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT NOT NULL, idx INTEGER NOT NULL, applies INTEGER NOT NULL)`); err != nil {
			return nil, err
		}
		err := tx.Exec(`INSERT INTO kv (key, value, idx, applies) VALUES (?, ?, ?, 1)
			ON CONFLICT (key) DO UPDATE SET value = excluded.value, idx = excluded.idx, applies = applies + 1`,
			f[1], strings.Join(f[2:], " "), index)
		if err != nil {
			return nil, err
		}
		if f[0] == "reject" {
			// The same key again breaks the primary key, after the row
			// above was written.
			err := tx.Exec(`INSERT INTO kv (key, value, idx, applies) VALUES (?, '', ?, 1)`, f[1], index)
			if err == nil {
				err = errors.New("the second insert did not fail")
			}
			return nil, err
		}
		return []byte("ok"), nil
	case "panic":
		panic("on request")
	case "check":
		var n int
		if err := tx.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'kv'`).Scan(&n); err != nil {
			return nil, err
		}
		var out strings.Builder
		for _, key := range f[1:] {
			var idx, applies uint64
			if n > 0 {
				err := tx.QueryRow(`SELECT idx, applies FROM kv WHERE key = ?`, key).Scan(&idx, &applies)
				if err != nil && !errors.Is(err, member.ErrNoRows) {
					return nil, err
				}
			}
			fmt.Fprintf(&out, "%s %d %d\n", key, idx, applies)
		}
		return []byte(out.String()), nil
	}
	return nil, fmt.Errorf("unknown operation %q", f[0])
}

func run(args []string) error {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	dir := fs.String("dir", "", "member directory")
	every := fs.Uint64("snapshot-every", 0, "entries between log snapshots (default 10,000)")
	def := member.DefaultCheckpoints()
	ckpt := fs.Duration("checkpoint-every", def.Every, "a background step runs at least this often while the log has uncopied frames; 0 turns the floor off")
	ckStep := fs.Int64("checkpoint-step", def.StepBytes, "uncopied log bytes that start a background step; 0 leaves only --checkpoint-every")
	ckRestart := fs.Int64("checkpoint-restart", def.RestartBytes, "log bytes past which the apply loop copies the rest, so the log restarts; 0 turns it off")
	ckCap := fs.Int64("checkpoint-cap", def.CapBytes, "log or uncopied bytes past which the apply loop waits and copies; 0 turns it off")
	ckSync := fs.Bool("checkpoint-sync", def.SyncDB, "sync the database file after each background step")
	fs.Parse(args)
	if *dir == "" {
		return errors.New("--dir is required")
	}
	if err := crashpoint.Check(member.CrashPoints); err != nil {
		return err
	}
	addrFile := filepath.Join(*dir, "kvmember.addr")
	os.Remove(addrFile)
	cp := def
	cp.Every, cp.StepBytes, cp.RestartBytes, cp.CapBytes, cp.SyncDB = *ckpt, *ckStep, *ckRestart, *ckCap, *ckSync
	m, err := member.Open(*dir, kv{}, member.Options{Checkpoints: cp, SnapshotEvery: *every})
	if err != nil {
		return err
	}
	st := m.Status()
	fmt.Printf("member %d leads at term %d; voters %v; log %d..%d; applied %d\n", st.ID, st.Term, st.Voters, st.FirstIndex, st.LastIndex, st.Applied)
	fmt.Printf("pragmas: %s\n", st.Pragmas)
	if st.RebuiltFrom > 0 {
		fmt.Printf("database rebuilt from snapshot %d and entries %d..%d\n", st.RebuiltFrom, st.RebuiltFrom+1, st.LastIndex)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /propose", func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		reply, err := m.Propose(r.Context(), body)
		if err != nil {
			http.Error(w, err.Error(), 503)
			return
		}
		json.NewEncoder(w).Encode(reply)
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(m.Status())
	})
	mux.HandleFunc("POST /snapshot", func(w http.ResponseWriter, r *http.Request) {
		idx, err := m.Snapshot()
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		fmt.Fprintln(w, idx)
	})
	mux.HandleFunc("GET /subscribe", func(w http.ResponseWriter, r *http.Request) {
		from, _ := strconv.ParseUint(r.URL.Query().Get("from"), 10, 64)
		to, _ := strconv.ParseUint(r.URL.Query().Get("to"), 10, 64)
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		ch, err := m.Subscribe(ctx, from)
		if err != nil {
			http.Error(w, err.Error(), 410)
			return
		}
		res := subscription{From: from}
		next := max(from, 1)
		for e := range ch {
			if e.Index != next {
				res.Gaps++
			}
			next = e.Index + 1
			res.Count++
			res.Last = e.Index
			if e.Failed != "" {
				res.Failed = append(res.Failed, failedEntry{e.Index, e.Failed})
			}
			if e.Index >= to {
				break
			}
		}
		json.NewEncoder(w).Encode(res)
	})
	go http.Serve(ln, mux)

	tmp := addrFile + ".tmp"
	if err := os.WriteFile(tmp, []byte(ln.Addr().String()), 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmp, addrFile); err != nil {
		return err
	}

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	<-sig
	os.Remove(addrFile)
	return m.Close()
}

type subscription struct {
	From, Count, Last, Gaps uint64
	Failed                  []failedEntry
}

type failedEntry struct {
	Index  uint64
	Reason string
}
