package main

// Stage 2 pass, part C: rebuild after an unclean stop, the default database check
// (internal/store/member/clean.go). Each case damages a copy of a member's directory, starts a
// server on it, and says whether the member trusted state.db, rebuilt it, refused to start, or
// served state that differs from what was committed. Unlike dbdamage, no copy is opened with
// SQLite before the trial, so the clean-stop marker's hash is not disturbed by the attack itself.

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

func init() { stage2Attacks["dbdamage2"] = attackDBDamage2 }

func attackDBDamage2() bool {
	ok := true
	tf, tok := makeTokens("dbd2", "owner")
	base := filepath.Join(*work, "dbd2")
	s := newServer("dbd2", tf, nil)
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
	time.Sleep(500 * time.Millisecond)
	for i := 0; i < 50; i++ {
		o.must("d", put("workload", fmt.Sprintf("x%d", i), img("1")))
	}
	s.stop()
	c1 := filepath.Join(base, "c1") // clean stop, marker present
	cpDir(s.dir, c1)
	truth1 := ""
	s.start()
	o = s.as(tok["owner"])
	truth1Check := stateOf(o)
	for i := 0; i < 30; i++ {
		o.must("d", put("workload", fmt.Sprintf("w0-%d", i), img("2")))
	}
	for i := 0; i < 10; i++ {
		o.must("d", del("workload", fmt.Sprintf("x%d", i)))
	}
	o.must("d", put("workload", "late", img("3")))
	truth2 := stateOf(o)
	s.stop()
	c2 := filepath.Join(base, "c2") // clean stop, marker present
	cpDir(s.dir, c2)
	_ = truth1
	// k2: c2 run on, 300 more single changesets, then kill -9 (no marker, frames in the WAL).
	s.start()
	o = s.as(tok["owner"])
	for i := 0; i < 300; i++ {
		o.must("d", put("workload", fmt.Sprintf("w1-%d", i%50), img(fmt.Sprintf("k%d", i))))
	}
	truthK := stateOf(o)
	s.kill9()
	k2 := filepath.Join(base, "k2")
	cpDir(s.dir, k2)
	say("setup: c1 and c2 stopped cleanly (c1 %d lines, c2 %d lines of state); k2 is c2 run on for 300 changesets and killed; files in c2: %s",
		strings.Count(truth1Check, "\n"), strings.Count(truth2, "\n"), listDir(c2))

	trial := func(what, from, want string, mutate func(dir string)) string {
		d := filepath.Join(base, "trial")
		os.RemoveAll(d)
		cpDir(from, d)
		if mutate != nil {
			mutate(d)
		}
		t := &server{dir: d, tokens: tf, errLog: filepath.Join(base, "trial.err")}
		os.Remove(t.errLog)
		err := startTry(t)
		log := strings.TrimSpace(readFile(t.errLog))
		var notes []string
		for _, l := range strings.Split(log, "\n") {
			if strings.Contains(l, "last stop") || strings.Contains(l, "database check") || strings.Contains(l, "rebuil") || strings.Contains(l, "refusing") ||
				strings.Contains(l, "panic") || strings.Contains(l, "raft log") || strings.Contains(l, "snapshot") || strings.Contains(l, "error") {
				if len(l) > 220 {
					l = l[:220] + "..."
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
			rebuilt := strings.Contains(log, "rebuilding") || strings.Contains(log, "rebuilt")
			switch {
			case got == want && rebuilt:
				how = "rebuilt; state correct"
			case got == want:
				how = "trusted state.db; state correct"
			default:
				how = fmt.Sprintf("served WRONG state (%d of %d lines differ)", diffLines(got, want), strings.Count(want, "\n"))
				if rebuilt {
					how = "rebuilt, but " + how
				}
			}
			if f := c.status()["failed_entries"]; f != 0 {
				how += fmt.Sprintf("; failed_entries %v", f)
			}
			t.stop()
		}
		say("%-78s -> %s", what, how)
		for i, n := range notes {
			if i >= 4 {
				break
			}
			say("      %s", n)
		}
		return how
	}
	wrongOK := map[string]bool{} // cases whose wrong state is outside the marker's model
	expectWrong := func(what string) { wrongOK[what] = true }
	results := map[string]string{}
	run := func(what, from, want string, mutate func(string)) {
		results[what] = trial(what, from, want, mutate)
	}

	db := func(d string) string { return filepath.Join(d, "state.db") }
	marker := func(d string) string { return filepath.Join(d, "CLEAN") }
	// Controls.
	run("C1 c2 untouched (clean stop)", c2, truth2, nil)
	run("C2 k2 untouched (killed)", k2, truthK, nil)
	run("C3 c2 opened once by sqlite3 (read-only query) before start", c2, truth2, func(d string) {
		if x, err := sql.Open("sqlite", db(d)); err == nil {
			var n int
			x.QueryRow(`SELECT count(*) FROM store_meta`).Scan(&n)
			x.Close()
		}
	})

	// Damage after a clean stop and after a kill.
	a1, _ := os.ReadFile(db(c1))
	b2, _ := os.ReadFile(db(c2))
	var diffPages []int64
	for p := int64(1); p*4096 <= int64(min(len(a1), len(b2))); p++ {
		if !bytes.Equal(a1[(p-1)*4096:p*4096], b2[(p-1)*4096:p*4096]) {
			diffPages = append(diffPages, p)
		}
	}
	say("pages that differ between c1 and c2: %d", len(diffPages))
	stale := func(d string) {
		f, _ := os.OpenFile(db(d), os.O_WRONLY, 0)
		for i, p := range diffPages {
			if i%3 == 0 && p > 2 {
				f.WriteAt(a1[(p-1)*4096:p*4096], (p-1)*4096)
			}
		}
		f.Close()
	}
	run("D1 after a clean stop: every third differing page (above 2) as in c1", c2, truth2, stale)
	run("D2 after a clean stop: one byte flipped in the last page", c2, truth2, func(d string) {
		f, _ := os.OpenFile(db(d), os.O_RDWR, 0)
		b := make([]byte, 1)
		sz := fileSize(db(d))
		f.ReadAt(b, sz-100)
		b[0] ^= 0xff
		f.WriteAt(b, sz-100)
		f.Close()
	})
	run("D3 after a kill: the same stale pages", k2, truthK, stale)
	run("D4 after a kill: state.db deleted, -wal kept", k2, truthK, func(d string) { os.Remove(db(d)) })

	// Markers: stale, forged, from elsewhere.
	run("M1 c2's state.db and CLEAN replaced by c1's (an older consistent pair)", c2, truth2, func(d string) {
		copyFile(db(c1), db(d))
		copyFile(marker(c1), marker(d))
	})
	run("M2 c2 with c1's CLEAN only", c2, truth2, func(d string) { copyFile(marker(c1), marker(d)) })
	run("M3 k2 (killed) with c2's CLEAN put back: the marker's removal lost, later writes kept", k2, truthK, func(d string) {
		copyFile(marker(c2), marker(d))
	})
	run("M4 k2 with c2's CLEAN and c2's state.db, no -wal: removal and every later db write lost", k2, truthK, func(d string) {
		copyFile(marker(c2), marker(d))
		copyFile(db(c2), db(d))
		os.Remove(db(d) + "-wal")
		os.Remove(db(d) + "-shm")
	})
	run("M5 k2 with c2's CLEAN and c2's state.db, but k2's -wal kept", k2, truthK, func(d string) {
		copyFile(marker(c2), marker(d))
		copyFile(db(c2), db(d))
	})
	forged := "M6 c2 with stale pages and CLEAN rewritten to the damaged file's size and SHA-256"
	expectWrong(forged)
	run(forged, c2, truth2, func(d string) {
		stale(d)
		rewriteMarker(d)
	})
	// A fork: two copies of c2 each take one different changeset and stop cleanly.
	forkOf := func(name, image string) (string, string) {
		d := filepath.Join(base, name)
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
		return d, st
	}
	fa, _ := forkOf("fork-a", "fa")
	fb, sb := forkOf("fork-b", "fb")
	m7 := "M7 fork b's dir with fork a's state.db and CLEAN (same index and term)"
	expectWrong(m7)
	run(m7, fb, sb, func(d string) {
		copyFile(db(fa), db(d))
		copyFile(marker(fa), marker(d))
	})
	run("M8 fork b's dir with fork a's state.db only", fb, sb, func(d string) { copyFile(db(fa), db(d)) })
	run("M9 fork b's dir with fork a's CLEAN only", fb, sb, func(d string) { copyFile(marker(fa), marker(d)) })
	run("M10 c2 with a CLEAN that is not JSON", c2, truth2, func(d string) { os.WriteFile(marker(d), []byte("garbage"), 0o644) })

	// The snapshot and the log.
	snapFiles := func(d, ext string) []string {
		m, _ := filepath.Glob(filepath.Join(d, "snap", "*."+ext))
		sort.Strings(m)
		return m
	}
	newest := func(d, ext string) string {
		m := snapFiles(d, ext)
		if len(m) == 0 {
			return ""
		}
		return m[len(m)-1]
	}
	segs := func(d string) []string {
		m, _ := filepath.Glob(filepath.Join(d, "raft", "*.seg"))
		sort.Strings(m)
		return m
	}
	say("c2: snapshots %v, segments %v", baseNames(snapFiles(c2, "snap")), baseNames(segs(c2)))
	flip := func(p string, at int64) {
		f, err := os.OpenFile(p, os.O_RDWR, 0)
		if err != nil {
			return
		}
		b := make([]byte, 1)
		f.ReadAt(b, at)
		b[0] ^= 0x5a
		f.WriteAt(b, at)
		f.Close()
	}
	for _, from := range []struct {
		name, dir, want string
	}{{"clean stop", c2, truth2}, {"kill", k2, truthK}} {
		run(fmt.Sprintf("S1 after a %s: newest snapshot's .data one byte flipped", from.name), from.dir, from.want, func(d string) {
			flip(newest(d, "data"), fileSize(newest(d, "data"))/2)
		})
		run(fmt.Sprintf("S2 after a %s: newest snapshot's .snap metadata one byte flipped", from.name), from.dir, from.want, func(d string) {
			flip(newest(d, "snap"), fileSize(newest(d, "snap"))-3)
		})
		run(fmt.Sprintf("S3 after a %s: newest snapshot (.snap and .data) deleted", from.name), from.dir, from.want, func(d string) {
			os.Remove(newest(d, "snap"))
			os.Remove(newest(d, "data"))
		})
		run(fmt.Sprintf("L1 after a %s: last segment, one byte flipped at 60%% of its length", from.name), from.dir, from.want, func(d string) {
			s := segs(d)
			p := s[len(s)-1]
			flip(p, fileSize(p)*6/10)
		})
		run(fmt.Sprintf("L2 after a %s: last segment cut to 60%% of its length", from.name), from.dir, from.want, func(d string) {
			s := segs(d)
			p := s[len(s)-1]
			os.Truncate(p, fileSize(p)*6/10)
		})
		if len(segs(from.dir)) > 1 {
			run(fmt.Sprintf("L3 after a %s: first segment, one byte flipped in the middle", from.name), from.dir, from.want, func(d string) {
				p := segs(d)[0]
				flip(p, fileSize(p)/2)
			})
		}
		run(fmt.Sprintf("B1 after a %s: snapshot .data and last segment both damaged", from.name), from.dir, from.want, func(d string) {
			flip(newest(d, "data"), fileSize(newest(d, "data"))/2)
			s := segs(d)
			flip(s[len(s)-1], fileSize(s[len(s)-1])*6/10)
		})
	}

	// Kills during the start and the rebuild, repeated on one directory, then a clean start.
	{
		d := filepath.Join(base, "killrb")
		cpDir(k2, d)
		r := rand.New(rand.NewSource(7))
		t := &server{dir: d, tokens: tf, errLog: filepath.Join(base, "killrb.err")}
		var delays []int
		for i := 0; i < 15; i++ {
			ms := 5 + r.Intn(400)
			delays = append(delays, ms)
			startNoWait(t)
			time.Sleep(time.Duration(ms) * time.Millisecond)
			t.kill9()
		}
		files := listDir(d)
		how := trial("K1 k2 killed 15 times during start or rebuild (5..405 ms), then started", d, truthK, nil)
		say("      kill delays ms %v; files before the last start: %s", delays, files)
		results["K1"] = how
	}
	// A kill right after the marker is taken: start c2 and kill as soon as CLEAN is gone.
	{
		d := filepath.Join(base, "killmk")
		cpDir(c2, d)
		t := &server{dir: d, tokens: tf, errLog: filepath.Join(base, "killmk.err")}
		startNoWait(t)
		for i := 0; i < 5000 && fileSize(marker(d)) >= 0; i++ {
			time.Sleep(100 * time.Microsecond)
		}
		t.kill9()
		results["K2"] = trial("K2 c2 killed as soon as CLEAN was removed, then started", d, truth2, nil)
	}
	// A write limit during the rebuild, as a full disk: the server runs with a file-size limit
	// below the snapshot's size, so the copy of the snapshot fails.
	{
		d := filepath.Join(base, "full")
		cpDir(k2, d)
		lim := fileSize(newest(d, "data")) / 2 / 1024 // in KiB for ulimit -f
		wrap := filepath.Join(base, "nextgen-fsize")
		os.WriteFile(wrap, []byte(fmt.Sprintf("#!/bin/sh\nulimit -f %d\nexec %s \"$@\"\n", lim, *bin)), 0o755)
		realBin := *bin
		*bin = wrap
		t := &server{dir: d, tokens: tf, errLog: filepath.Join(base, "full.err")}
		err := startTry(t)
		*bin = realBin
		msg := ""
		for _, l := range strings.Split(readFile(t.errLog), "\n") {
			if strings.TrimSpace(l) != "" {
				msg = l
			}
		}
		if err == nil {
			say("F1 rebuild with a %d KiB file-size limit (snapshot %d bytes): started anyway", lim, fileSize(newest(d, "data")))
			t.kill9()
		} else {
			say("F1 rebuild with a %d KiB file-size limit (snapshot %d bytes): refused to start; last line: %.200s", lim, fileSize(newest(d, "data")), msg)
		}
		say("      files after: %s", listDir(d))
		results["F1"] = trial("F1b the same directory started again with no limit", d, truthK, nil)
	}

	for what, how := range results {
		if strings.Contains(how, "WRONG") && !wrongOK[what] {
			broke(&ok, "%s: %s", what, how)
		}
	}
	return ok
}

// startNoWait starts the server and returns at once.
func startNoWait(s *server) {
	os.Remove(filepath.Join(s.dir, "nextgen.addr"))
	s.cmd = nil
	defer func() { recover() }()
	args := append([]string{"server", "--dir", s.dir, "--tokens", s.tokens}, s.flags...)
	cmd := exec.Command(*bin, args...)
	ef, _ := os.OpenFile(s.errLog, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	cmd.Stderr, cmd.Stdout = ef, ef
	if cmd.Start() == nil {
		s.cmd = cmd
		go cmd.Wait()
	}
}

// rewriteMarker makes CLEAN describe state.db as it is now, keeping the applied index and term.
func rewriteMarker(d string) {
	var m map[string]any
	json.Unmarshal([]byte(readFile(filepath.Join(d, "CLEAN"))), &m)
	b, _ := os.ReadFile(filepath.Join(d, "state.db"))
	sum := sha256.Sum256(b)
	m["db_size"] = len(b)
	m["db_sha256"] = hex.EncodeToString(sum[:])
	out, _ := json.Marshal(m)
	os.WriteFile(filepath.Join(d, "CLEAN"), out, 0o644)
}

func listDir(d string) string {
	var out []string
	filepath.Walk(d, func(p string, fi os.FileInfo, err error) error {
		if err == nil && !fi.IsDir() {
			r, _ := filepath.Rel(d, p)
			out = append(out, fmt.Sprintf("%s(%d)", r, fi.Size()))
		}
		return nil
	})
	return strings.Join(out, " ")
}

func baseNames(ps []string) []string {
	var out []string
	for _, p := range ps {
		out = append(out, filepath.Base(p))
	}
	return out
}
