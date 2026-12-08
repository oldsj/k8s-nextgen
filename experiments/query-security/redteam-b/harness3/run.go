package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync/atomic"
	"time"

	"modernc.org/libc"
	sqlite3 "modernc.org/sqlite/lib"
)

type budget struct {
	deadline time.Duration
	maxRows  int
	maxBytes int
	watchdog bool // our own sqlite3_interrupt timer, covering every step
}

var defaultBudget = budget{deadline: 200 * time.Millisecond, maxRows: 1000, maxBytes: 1 << 20, watchdog: true}

// Per-actor deadline overrides (the operator's knob, not the tenant's).
var actorDeadline = map[string]time.Duration{"ops": 500 * time.Millisecond}

type result struct {
	header  []string
	rows    [][]string
	elapsed time.Duration
	over    string        // "", time, rows, bytes, memory
	err     error         // scrubbed SQL error or rejection
	late    time.Duration // time from deadline to return, when over time
}

type errOver struct{ what string }

func (e errOver) Error() string { return "over budget: " + e.what }

func (v *vconn) interrupt() {
	tls := libc.NewTLS()
	sqlite3.Xsqlite3_interrupt(tls, v.handle)
	tls.Close()
}

// exec runs one statement on an armed connection under the budget. out, if
// not nil, receives TSV as rows arrive.
func (v *vconn) exec(sqlText string, args []any, b budget, out io.Writer) *result {
	r := &result{}
	start := time.Now()
	ctx, cancel := context.WithCancel(context.Background())
	if b.deadline > 0 {
		ctx, cancel = context.WithTimeout(context.Background(), b.deadline)
	}
	defer cancel()
	// B6 fix: the interrupt and the end of the statement are exclusive. The
	// timer interrupts only under v.mu, only while this statement (by
	// generation) is still running; finish clears it under the same lock.
	v.mu.Lock()
	v.gen++
	myGen := v.gen
	v.running = true
	v.mu.Unlock()
	var fired atomic.Bool
	if b.watchdog && b.deadline > 0 {
		t := time.AfterFunc(b.deadline, func() {
			v.mu.Lock()
			defer v.mu.Unlock()
			if v.running && v.gen == myGen {
				fired.Store(true)
				v.interrupt()
			}
		})
		defer t.Stop()
	}
	finish := func(err error) *result {
		v.mu.Lock()
		v.running = false
		v.mu.Unlock()
		r.elapsed = time.Since(start)
		if err != nil {
			r.over = classify(err, ctx, fired.Load())
			if r.over == "" {
				r.err = errors.New(v.scrub(err.Error()))
			}
		}
		if r.over == "time" {
			r.late = r.elapsed - b.deadline
		}
		return r
	}
	rows, err := v.c.QueryContext(ctx, sqlText, args...)
	if err != nil {
		return finish(err)
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	if r.header == nil {
		r.header = cols
	}
	if out != nil {
		fmt.Fprintln(out, strings.Join(r.header, "\t"))
	}
	vals := make([]any, len(cols))
	ptrs := make([]any, len(cols))
	for i := range vals {
		ptrs[i] = &vals[i]
	}
	bytes := 0
	for rows.Next() {
		if len(r.rows) >= b.maxRows {
			rows.Close()
			r.over = "rows"
			return finish(nil)
		}
		if err := rows.Scan(ptrs...); err != nil {
			return finish(err)
		}
		rec := make([]string, len(vals))
		for i, x := range vals {
			switch t := x.(type) {
			case nil:
				rec[i] = "NULL"
			case []byte:
				rec[i] = string(t)
			default:
				rec[i] = fmt.Sprint(t)
			}
			bytes += len(rec[i]) + 1
		}
		if bytes > b.maxBytes {
			rows.Close()
			r.over = "bytes"
			return finish(nil)
		}
		r.rows = append(r.rows, rec)
		if out != nil {
			fmt.Fprintln(out, strings.Join(rec, "\t"))
		}
	}
	if err := rows.Err(); err != nil {
		return finish(err)
	}
	return finish(nil)
}

func classify(err error, ctx context.Context, fired bool) string {
	msg := err.Error()
	switch {
	case errors.Is(err, context.DeadlineExceeded), ctx.Err() != nil, fired && strings.Contains(msg, "interrupt"):
		return "time"
	case strings.Contains(msg, "out of memory"), strings.Contains(msg, "string or blob too big"):
		return "memory"
	}
	return ""
}

// request is one `qs query`.
type request struct {
	actor, tenant, asOf, mode, sql string
	guarded                        bool
	noLimits                       bool
}

const historyStart = "2026-11-01T00:00:00Z"

func parseAsOf(s string) (string, error) {
	if s == "" {
		return time.Now().UTC().Format(time.RFC3339), nil
	}
	t, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return "", fmt.Errorf("bad --as-of: want RFC 3339, such as 2026-12-03T03:00:00Z")
	}
	return t.UTC().Format(time.RFC3339), nil
}

// prepare resolves the scope, builds views and arms the connection, and
// returns the SQL to run (the tenant's own in v, G's output in g and gv).
func prepare(meta *sql.DB, v *vconn, rq request) (*scope, string, []any, []string, error) {
	asOf, err := parseAsOf(rq.asOf)
	if err != nil {
		return nil, "", nil, nil, err
	}
	now := time.Now().UTC().Format(time.RFC3339)
	s, err := resolve(meta, rq.actor, rq.tenant, asOf, now)
	if err != nil {
		return nil, "", nil, nil, err
	}
	ctx := context.Background()
	if err := v.build(ctx, s, rq.guarded); err != nil {
		return nil, "", nil, nil, err
	}
	v.userSQL = rq.sql
	sqlText, args := rq.sql, []any(nil)
	var header []string
	switch rq.mode {
	case "v":
		if err := precheckRaw(rq.sql); err != nil {
			return nil, "", nil, nil, err
		}
	case "g", "gv":
		sel, err := gParse(rq.sql)
		if err != nil {
			return nil, "", nil, nil, err
		}
		c, err := gCompile(sel, s)
		if err != nil {
			return nil, "", nil, nil, err
		}
		sqlText, args, header = c.sql, c.args, c.header
	default:
		return nil, "", nil, nil, fmt.Errorf("unknown mode")
	}
	if err := v.arm(rq.mode != "g", !rq.noLimits); err != nil {
		return nil, "", nil, nil, err
	}
	return s, sqlText, args, header, nil
}

func coverage(asOf string) string {
	if asOf < historyStart {
		return "none(history starts " + historyStart + ")"
	}
	return "complete"
}
