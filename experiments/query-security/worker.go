package main

// Fix round: a tenant query runs in a worker process. The worker opens the
// database read-only, runs one request (--one) or a stream of requests (a
// long-lived worker in a per-tenant pool), and answers on stdout with JSON
// lines. The supervisor (supervisor.go) admits, places in cgroups and kills.

import (
	"bufio"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"time"
)

type wreq struct {
	ID         string
	Actor      string
	Tenant     string
	AsOf       string
	Mode       string
	SQL        string
	DeadlineMS int // 0: the actor's default
}

type wres struct {
	ID        string
	Started   bool `json:",omitempty"` // first line: the worker begins executing
	Header    []string
	Rows      [][]string
	ElapsedUS int64
	Over      string
	Err       string // what the tenant sees
	Detail    string // server side only
	Coverage  string
	// Filled by the supervisor.
	QueueUS, SpawnUS, TotalUS int64 `json:",omitempty"`
	Killed                    bool  `json:",omitempty"`
}

func newRef() string {
	var b [6]byte
	rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// rejected is the one message for every failed statement (fix round, F1).
func rejected(id string) string { return "query rejected (ref " + id + ")" }

func serverLog(rq wreq, detail string) {
	f, err := os.OpenFile(envOr("QS_LOG", "run/server.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s ref=%s actor=%s mode=%s detail=%q sql=%q\n", time.Now().UTC().Format(time.RFC3339Nano), rq.ID, rq.Actor, rq.Mode, detail, rq.SQL)
}

// runRequest runs one request on a connection: shared by the in-process
// path and the worker.
func runRequest(meta *sql.DB, v *vconn, rq wreq) *wres {
	out := &wres{ID: rq.ID}
	fail := func(detail string) *wres {
		out.Detail = detail
		out.Err = rejected(rq.ID)
		if legacy {
			out.Err = v.scrub(detail)
		}
		return out
	}
	s, sqlText, args, header, err := prepare(meta, v, request{actor: rq.Actor, tenant: rq.Tenant, asOf: rq.AsOf, mode: rq.Mode, sql: rq.SQL, guarded: true})
	if err != nil {
		return fail(err.Error())
	}
	b := defaultBudget
	if os.Getenv("QS_NO_WATCHDOG") != "" {
		b.watchdog = false
	}
	if d, ok := actorDeadline[rq.Actor]; ok {
		b.deadline = d
	}
	if rq.DeadlineMS > 0 {
		b.deadline = time.Duration(rq.DeadlineMS) * time.Millisecond
	}
	r := v.exec(sqlText, args, b, nil)
	out.Header, out.Rows, out.ElapsedUS, out.Over = r.header, r.rows, r.elapsed.Microseconds(), r.over
	if header != nil {
		out.Header = header
	}
	out.Coverage = coverage(s.AsOf)
	if r.err != nil {
		return fail(r.err.Error())
	}
	return out
}

// cmdWorker: `qs worker [--one]`. Requests on stdin, results on stdout.
func cmdWorker(argv []string) int {
	one := len(argv) > 0 && argv[0] == "--one"
	meta := openMeta()
	defer meta.Close()
	v, err := openV(dbPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "worker open:", err)
		return 1
	}
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 1<<20), 1<<20)
	enc := json.NewEncoder(os.Stdout)
	for in.Scan() {
		var rq wreq
		if err := json.Unmarshal(in.Bytes(), &rq); err != nil {
			return 1
		}
		enc.Encode(wres{ID: rq.ID, Started: true})
		enc.Encode(runRequest(meta, v, rq))
		if one {
			return 0
		}
	}
	return 0
}
