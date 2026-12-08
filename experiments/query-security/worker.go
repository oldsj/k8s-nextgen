package main

// Fix round: a tenant query runs in a worker process. The worker opens the
// database read-only, runs one request (--one) or a stream of requests (a
// long-lived worker in a per-tenant pool), and answers on stdout with JSON
// lines. The supervisor (supervisor.go) admits, places in cgroups and kills.

import (
	"bufio"
	"bytes"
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
	DeadlineMS int    // 0: the actor's default
	DB         string `json:",omitempty"` // read this file instead (a read copy)
	Immutable  bool   `json:",omitempty"`
}

type wres struct {
	ID        string
	Started   bool       `json:",omitempty"` // first line: the worker begins executing
	Header    []string   `json:",omitempty"`
	Row       []string   `json:",omitempty"` // one streamed row
	Done      bool       `json:",omitempty"` // last line of a result
	Rows      [][]string `json:"-"`
	RSSKB     int64      `json:",omitempty"` // the worker's resident memory after the query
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

// cmdWorker: `qs worker [--one]`. Requests on stdin; for each, a Started
// line, the header, one line per row and a Done line on stdout. The byte cap
// is applied to the encoded lines (second fix round, B10).
func cmdWorker(argv []string) int {
	one := len(argv) > 0 && argv[0] == "--one"
	wireCap := defaultBudget.maxBytes
	if w := os.Getenv("QS_WIRE_BYTES"); w != "" {
		fmt.Sscan(w, &wireCap)
	}
	var meta *sql.DB
	var v *vconn
	cur := ""
	open := func(path string, immutable bool) error {
		if v != nil && path == cur {
			return nil
		}
		if v != nil {
			v.close()
			meta.Close()
		}
		dbPath, dbImmutable, cur = path, immutable, path
		meta = openMeta()
		var err error
		v, err = openV(path)
		return err
	}
	if err := open(dbPath, false); err != nil {
		fmt.Fprintln(os.Stderr, "worker open:", err)
		return 1
	}
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 1<<20), 1<<20)
	w := bufio.NewWriterSize(os.Stdout, 64*1024)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	for in.Scan() {
		var rq wreq
		if err := json.Unmarshal(in.Bytes(), &rq); err != nil {
			return 1
		}
		if rq.DB != "" {
			if err := open(rq.DB, rq.Immutable); err != nil {
				fmt.Fprintln(os.Stderr, "worker open:", err)
				return 1
			}
		}
		enc.Encode(wres{ID: rq.ID, Started: true})
		w.Flush()
		r := runRequest(meta, v, rq)
		sent := 0
		var buf bytes.Buffer
		be := json.NewEncoder(&buf)
		be.SetEscapeHTML(false)
		emit := func(x wres) bool {
			buf.Reset()
			be.Encode(x)
			sent += buf.Len()
			if sent > wireCap {
				return false
			}
			w.Write(buf.Bytes())
			return true
		}
		ok := true
		if r.Header != nil {
			ok = emit(wres{Header: r.Header})
		}
		for _, row := range r.Rows {
			if !ok {
				break
			}
			if row == nil {
				row = []string{}
			}
			ok = emit(wres{Row: row})
		}
		r.Rows, r.Header = nil, nil
		if !ok {
			r.Over = "bytes"
		}
		r.Done = true
		r.RSSKB = rssKB()
		enc.Encode(r)
		w.Flush()
		if one {
			return 0
		}
	}
	return 0
}
