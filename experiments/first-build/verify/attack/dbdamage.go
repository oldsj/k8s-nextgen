package main

// Second pass, at f285bcb: the database check at start. state.db is damaged while the server is
// down, and each case says whether the member rebuilt, refused to start, or served state that
// differs from what was committed.

import (
	"bytes"
	"database/sql"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

func attackDBDamage() bool {
	ok := true
	tf, tok := makeTokens("dbd", "owner")
	s := newServer("dbd", tf, nil)
	s.start()
	o := s.as(tok["owner"])
	o.tenant("d", "root")
	img := func(v string) map[string]any {
		return map[string]any{"image": "docker.io/library/busybox:" + v, "calls": []string{}}
	}
	for c := 0; c < 4; c++ {
		var ch []chg
		for i := 0; i < 50; i++ {
			ch = append(ch, put("workload", fmt.Sprintf("w%d-%d", c, i), img("1")))
		}
		o.must("d", ch...)
	}
	if code, _, _ := o.post("/v1/snapshot", map[string]any{}); code != 200 {
		say("POST /v1/snapshot: HTTP %d", code)
	}
	for i := 0; i < 50; i++ {
		o.must("d", put("workload", fmt.Sprintf("x%d", i), img("1")))
	}
	s.stop()
	base := filepath.Join(*work, "dbd")
	c1 := filepath.Join(base, "c1")
	cpDir(s.dir, c1)
	s.start()
	o = s.as(tok["owner"])
	for i := 0; i < 30; i++ {
		o.must("d", put("workload", fmt.Sprintf("w0-%d", i), img("2")))
	}
	for i := 0; i < 10; i++ {
		o.must("d", del("workload", fmt.Sprintf("x%d", i)))
	}
	o.must("d", put("workload", "late", img("3")))
	truth := stateOf(o)
	truthApplied := o.status()["applied"]
	s.stop()
	c2 := filepath.Join(base, "c2")
	cpDir(s.dir, c2)
	for _, d := range []string{c1, c2} {
		checkpointDB(filepath.Join(d, "state.db"))
	}
	say("setup: c1 and c2 copies of the data directory; c2 applied %v, %d lines of state; WAL after a clean stop and a checkpoint: %d bytes",
		truthApplied, strings.Count(truth, "\n"), fileSize(filepath.Join(c2, "state.db-wal")))

	type outcome struct{ what, how string }
	var outcomes []outcome
	trial := func(what string, from string, want string, wantApplied float64, mutate func(dir string)) string {
		d := filepath.Join(base, "trial")
		os.RemoveAll(d)
		cpDir(from, d)
		mutate(d)
		t := &server{dir: d, tokens: tf, errLog: filepath.Join(base, "trial.err")}
		os.Remove(t.errLog)
		err := startTry(t)
		log := strings.TrimSpace(readFile(t.errLog))
		var notes []string
		for _, l := range strings.Split(log, "\n") {
			if strings.Contains(l, "database check") || strings.Contains(l, "rebuil") || strings.Contains(l, "refusing") || strings.Contains(l, "panic") || strings.Contains(l, "fatal") || strings.Contains(l, "malformed") {
				if len(l) > 150 {
					l = l[:150] + "..."
				}
				notes = append(notes, l)
			}
		}
		how := ""
		if err != nil {
			how = "refused to start"
		} else {
			c := t.as(tok["owner"])
			got := stateOf(c)
			applied := c.status()["applied"]
			rebuilt := strings.Contains(log, "found damage") || strings.Contains(log, "rebuilt from")
			switch {
			case got == want && rebuilt:
				how = "rebuilt; state correct"
			case got == want:
				how = "served; state correct"
			default:
				how = fmt.Sprintf("served WRONG state (%d of %d lines differ; applied %v, want %v)", diffLines(got, want), strings.Count(want, "\n"), applied, wantApplied)
				if rebuilt {
					how = "rebuilt, but " + how
				}
			}
			f := c.status()["failed_entries"]
			if f != 0 {
				how += fmt.Sprintf("; failed_entries %v", f)
			}
			t.stop()
		}
		say("%-66s -> %s", what, how)
		for _, n := range notes {
			say("      %s", n)
		}
		outcomes = append(outcomes, outcome{what, how})
		return how
	}
	pageSize := int64(4096)

	// D1: a page of one index zeroed.
	idx := indexLeaves(filepath.Join(c2, "state.db"))
	for i, p := range idx {
		if i >= 6 {
			break
		}
		trial(fmt.Sprintf("index %s: page %d zeroed", p.name, p.page), c2, truth, truthApplied, func(d string) {
			zeroPage(filepath.Join(d, "state.db"), p.page, pageSize)
		})
	}

	// D2: the file truncated.
	sz := fileSize(filepath.Join(c2, "state.db"))
	for _, c := range []struct {
		what string
		to   int64
	}{{"truncated to half", (sz / 2 / pageSize) * pageSize}, {"its last page cut off", sz - pageSize}, {"truncated to 0 bytes", 0}, {"truncated mid-page", sz - pageSize/2}} {
		trial("state.db "+c.what, c2, truth, truthApplied, func(d string) {
			os.Truncate(filepath.Join(d, "state.db"), c.to)
		})
	}

	// D3: an older copy of the whole file.
	trial("state.db replaced by the older copy c1 (its own applied index)", c2, truth, truthApplied, func(d string) {
		copyFile(filepath.Join(c1, "state.db"), filepath.Join(d, "state.db"))
	})
	var a2, t2 int64
	if db, err := sql.Open("sqlite", "file:"+filepath.Join(c2, "state.db")+"?mode=ro"); err == nil {
		db.QueryRow(`SELECT applied_index, applied_term FROM store_meta WHERE id = 1`).Scan(&a2, &t2)
		db.Close()
	}
	trial(fmt.Sprintf("the older copy c1 with store_meta set to c2's (%d, term %d)", a2, t2), c2, truth, truthApplied, func(d string) {
		p := filepath.Join(d, "state.db")
		copyFile(filepath.Join(c1, "state.db"), p)
		db, _ := sql.Open("sqlite", p)
		db.Exec(`UPDATE store_meta SET applied_index = ?, applied_term = ? WHERE id = 1`, a2, t2)
		db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
		db.Close()
	})
	// A fork: two copies of c2 each start and take one different changeset, so both databases
	// end at the same applied index and term. One database is then put in the other's place.
	{
		forkOf := func(name, image string) (string, string) {
			d := filepath.Join(base, name)
			os.RemoveAll(d)
			cpDir(c2, d)
			f := &server{dir: d, tokens: tf, errLog: filepath.Join(base, name+".err")}
			if err := startTry(f); err != nil {
				say("fork %s did not start: %v", name, err)
				return d, ""
			}
			c := f.as(tok["owner"])
			c.must("d", put("workload", "late", img(image)))
			st := stateOf(c)
			f.stop()
			checkpointDB(filepath.Join(d, "state.db"))
			return d, st
		}
		fa, _ := forkOf("fork-a", "fa")
		fb, sb := forkOf("fork-b", "fb")
		var ia, ta, ib, tb int64
		for _, x := range []struct {
			d    string
			i, t *int64
		}{{fa, &ia, &ta}, {fb, &ib, &tb}} {
			if db, err := sql.Open("sqlite", "file:"+filepath.Join(x.d, "state.db")+"?mode=ro"); err == nil {
				db.QueryRow(`SELECT applied_index, applied_term FROM store_meta WHERE id = 1`).Scan(x.i, x.t)
				db.Close()
			}
		}
		trial(fmt.Sprintf("fork b's dir with fork a's state.db (a %d/%d, b %d/%d)", ia, ta, ib, tb), fb, sb, 0, func(d string) {
			copyFile(filepath.Join(fa, "state.db"), filepath.Join(d, "state.db"))
		})
	}

	// D4: a stale -wal. Run from c2, kill -9 with frames in the WAL, keep that WAL; restart,
	// write more, and put the old WAL back, once beside the newer WAL's database (killed again)
	// and once beside a cleanly stopped one.
	{
		d := filepath.Join(base, "walrun")
		os.RemoveAll(d)
		cpDir(c2, d)
		w := &server{dir: d, tokens: tf, errLog: filepath.Join(base, "walrun.err")}
		if err := startTry(w); err == nil {
			c := w.as(tok["owner"])
			for i := 0; i < 20; i++ {
				c.must("d", put("workload", fmt.Sprintf("w1-%d", i), img("4")))
			}
			w.kill9()
			w1 := filepath.Join(base, "w1.wal")
			copyFile(filepath.Join(d, "state.db-wal"), w1)
			say("WAL after kill -9 at T1: %d bytes", fileSize(w1))
			startTry(w)
			c = w.as(tok["owner"])
			for i := 0; i < 20; i++ {
				c.must("d", put("workload", fmt.Sprintf("w2-%d", i), img("5")))
				c.must("d", put("workload", fmt.Sprintf("w1-%d", i), img("6")))
			}
			tr := stateOf(c)
			ta := c.status()["applied"]
			w.kill9()
			say("WAL after kill -9 at T2: %d bytes", fileSize(filepath.Join(d, "state.db-wal")))
			k2 := filepath.Join(base, "k2")
			os.RemoveAll(k2)
			cpDir(d, k2)
			trial("killed at T2; the T2 -wal replaced by T1's", k2, tr, ta, func(x string) {
				copyFile(w1, filepath.Join(x, "state.db-wal"))
				os.Remove(filepath.Join(x, "state.db-shm"))
			})
			trial("killed at T2; the T2 -wal replaced by T1's, -shm kept", k2, tr, ta, func(x string) {
				copyFile(w1, filepath.Join(x, "state.db-wal"))
			})
			trial("killed at T2; no change (control)", k2, tr, ta, func(x string) {})
			startTry(w)
			w.stop()
			checkpointDB(filepath.Join(d, "state.db"))
			trial("stopped cleanly after T2; T1's -wal put beside it", d, tr, ta, func(x string) {
				copyFile(w1, filepath.Join(x, "state.db-wal"))
				os.Remove(filepath.Join(x, "state.db-shm"))
			})
		} else {
			say("walrun did not start: %v", err)
		}
	}

	// D5: stale pages. For each page that differs between c1 and c2, c1's version of that one
	// page is put in c2's file, as a disk that lost a write would return it.
	{
		a, _ := os.ReadFile(filepath.Join(c1, "state.db"))
		b, _ := os.ReadFile(filepath.Join(c2, "state.db"))
		owner := pageOwners(filepath.Join(c2, "state.db"))
		var pages []int64
		for p := int64(1); p*pageSize <= int64(min(len(a), len(b))); p++ {
			if !bytes.Equal(a[(p-1)*pageSize:p*pageSize], b[(p-1)*pageSize:p*pageSize]) {
				pages = append(pages, p)
			}
		}
		say("pages that differ between c1 and c2 within c1's length: %d of %d", len(pages), len(a)/int(pageSize))
		counts := map[string]int{}
		for i, p := range pages {
			if i >= 60 {
				break
			}
			what := fmt.Sprintf("page %d (%s) as it was in c1", p, owner[p])
			how := trial(what, c2, truth, truthApplied, func(d string) {
				f, _ := os.OpenFile(filepath.Join(d, "state.db"), os.O_WRONLY, 0)
				f.WriteAt(a[(p-1)*pageSize:p*pageSize], (p-1)*pageSize)
				f.Close()
			})
			k := how
			if i := strings.Index(k, " ("); i > 0 {
				k = k[:i]
			}
			counts[k]++
			if strings.Contains(how, "WRONG") {
				broke(&ok, "a stale page %d (%s) passed the start's check and the member served wrong state", p, owner[p])
			}
		}
		say("stale pages: %v", counts)
	}
	for _, x := range outcomes {
		if strings.Contains(x.how, "WRONG") && !strings.Contains(x.what, "store_meta set") && !strings.Contains(x.what, "fork") && !strings.Contains(x.what, "page ") {
			broke(&ok, "%s: %s", x.what, x.how)
		}
	}
	return ok
}

func startTry(s *server) (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("%v", r)
		}
	}()
	s.start()
	return nil
}

func stateOf(c *client) string {
	var lines []string
	for _, x := range c.list("d", "workload") {
		var img string
		for _, f := range x.Fields {
			if f.Name == "image" {
				img = string(f.Value)
			}
		}
		lines = append(lines, x.Name+" "+x.ID+" "+img)
	}
	sort.Strings(lines)
	return strings.Join(lines, "\n") + "\n"
}

func diffLines(a, b string) int {
	m := map[string]int{}
	for _, l := range strings.Split(a, "\n") {
		m[l]++
	}
	for _, l := range strings.Split(b, "\n") {
		m[l]--
	}
	n := 0
	for _, v := range m {
		if v != 0 {
			n++
		}
	}
	return n
}

func cpDir(from, to string) {
	os.RemoveAll(to)
	if out, err := exec.Command("cp", "-a", from, to).CombinedOutput(); err != nil {
		panic(fmt.Sprintf("cp: %v %s", err, out))
	}
}

func copyFile(from, to string) {
	b, err := os.ReadFile(from)
	if err != nil {
		panic(err)
	}
	if err := os.WriteFile(to, b, 0o644); err != nil {
		panic(err)
	}
}

func readFile(p string) string { b, _ := os.ReadFile(p); return string(b) }

func fileSize(p string) int64 {
	fi, err := os.Stat(p)
	if err != nil {
		return -1
	}
	return fi.Size()
}

func checkpointDB(p string) {
	db, err := sql.Open("sqlite", p)
	if err != nil {
		return
	}
	db.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
	db.Close()
	time.Sleep(10 * time.Millisecond)
}

func zeroPage(p string, page, size int64) {
	f, _ := os.OpenFile(p, os.O_WRONLY, 0)
	f.WriteAt(make([]byte, size), (page-1)*size)
	f.Close()
}

type idxPage struct {
	name string
	page int64
}

// indexLeaves lists one leaf page of each index (dbstat if built in, else the root page).
func indexLeaves(p string) []idxPage {
	db, err := sql.Open("sqlite", "file:"+p+"?mode=ro")
	if err != nil {
		return nil
	}
	defer db.Close()
	var out []idxPage
	rows, err := db.Query(`SELECT name, rootpage FROM sqlite_schema WHERE type = 'index' AND rootpage > 0 ORDER BY rootpage`)
	if err != nil {
		return nil
	}
	var names []idxPage
	for rows.Next() {
		var x idxPage
		rows.Scan(&x.name, &x.page)
		names = append(names, x)
	}
	rows.Close()
	// Prefer the largest indexes: they have leaves under the root.
	type sized struct {
		idxPage
		n int
	}
	var ss []sized
	for _, x := range names {
		var n int
		var leaf int64
		if db.QueryRow(`SELECT count(*), max(pageno) FROM dbstat WHERE name = ? AND pagetype = 'leaf'`, x.name).Scan(&n, &leaf) == nil && leaf > 0 {
			ss = append(ss, sized{idxPage{x.name, leaf}, n})
		} else {
			ss = append(ss, sized{x, 0})
		}
	}
	sort.Slice(ss, func(i, j int) bool { return ss[i].n > ss[j].n })
	for _, x := range ss {
		out = append(out, x.idxPage)
	}
	return out
}

// pageOwners maps page numbers to the table or index that owns them, via dbstat when built in.
func pageOwners(p string) map[int64]string {
	out := map[int64]string{}
	db, err := sql.Open("sqlite", "file:"+p+"?mode=ro")
	if err != nil {
		return out
	}
	defer db.Close()
	rows, err := db.Query(`SELECT name, pageno, pagetype FROM dbstat`)
	if err != nil {
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var n, t string
		var pg int64
		rows.Scan(&n, &pg, &t)
		out[pg] = n + " " + t
	}
	return out
}
