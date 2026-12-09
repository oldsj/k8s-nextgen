package main

// Foundation pass, attack 1: the damaged-log cut on the chained log (segment format 2,
// internal/store/raftlog). Each case damages a copy of a killed (or cleanly stopped) member's
// directory, starts a server on it, and runs `nextgen log verify` on the damaged copy. Expected:
// every damage short of a torn tail is refused at start or named by log verify, and no damage
// makes the member serve a shorter or different log without saying so.

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"
)

func init() { stage2Attacks["logcut"] = attackLogCut }

var lcCRC = crc32.MakeTable(crc32.Castagnoli)

type lcRec struct {
	off, n int // record start and total length in the segment
	typ    byte
	body   []byte
}

func lcRecords(b []byte) []lcRec {
	var out []lcRec
	off := 24
	for off+8 <= len(b) {
		l := int(binary.LittleEndian.Uint32(b[off:]))
		if l == 0 || off+8+l > len(b) {
			break
		}
		out = append(out, lcRec{off: off, n: 8 + l, typ: b[off+8], body: append([]byte(nil), b[off+9:off+8+l]...)})
		off += 8 + l
	}
	return out
}

func lcFrame(typ byte, body []byte) []byte {
	c := crc32.Update(crc32.Checksum([]byte{typ}, lcCRC), lcCRC, body)
	out := binary.LittleEndian.AppendUint32(nil, uint32(1+len(body)))
	out = binary.LittleEndian.AppendUint32(out, c)
	out = append(out, typ)
	return append(out, body...)
}

func lcChainNext(prev [32]byte, index, term uint64, ph [32]byte) [32]byte {
	var b [80]byte
	copy(b[:], prev[:])
	binary.LittleEndian.PutUint64(b[32:], index)
	binary.LittleEndian.PutUint64(b[40:], term)
	copy(b[48:], ph[:])
	return sha256.Sum256(b[:])
}

func attackLogCut() bool {
	ok := true
	tf, tok := makeTokens("lc", "owner")
	flags := []string{"--log-segment-bytes", "4096"}
	s := newServer("lc", tf, nil, flags...)
	s.start()
	o := s.as(tok["owner"])
	o.tenant("d", "root")
	img := func(v string) map[string]any {
		return map[string]any{"image": "docker.io/library/busybox:" + v, "calls": []string{}}
	}
	for i := 0; i < 80; i++ {
		o.must("d", put("workload", fmt.Sprintf("w%d", i), img("aa")))
	}
	o.post("/v1/snapshot", map[string]any{})
	for i := 0; i < 60; i++ {
		o.must("d", put("workload", fmt.Sprintf("y%d", i), img("aa")))
	}
	o.post("/v1/snapshot", map[string]any{})
	for i := 0; i < 40; i++ {
		o.must("d", put("workload", fmt.Sprintf("z%d", i), img("aa")))
	}
	truthC := stateOf(o)
	s.stop()
	base := filepath.Join(*work, "lcw")
	os.MkdirAll(base, 0o755)
	c := filepath.Join(base, "c")
	cpDir(s.dir, c)
	s.start()
	o = s.as(tok["owner"])
	for i := 0; i < 40; i++ {
		o.must("d", put("workload", fmt.Sprintf("k%d", i), img("aa")))
	}
	truthK := stateOf(o)
	s.kill9()
	k := filepath.Join(base, "k")
	cpDir(s.dir, k)
	live := func(d string) []string {
		m, _ := filepath.Glob(filepath.Join(d, "raft", "*.seg"))
		sort.Strings(m)
		return m
	}
	sealed := func(d string) []string {
		m, _ := filepath.Glob(filepath.Join(d, "raft", "history", "*.seg"))
		sort.Strings(m)
		return m
	}
	say("setup: k has %d live and %d sealed segments; snapshots %s", len(live(k)), len(sealed(k)), listDir(filepath.Join(k, "snap")))

	verifyOut := func(d string) string {
		b, err := exec.Command(*bin, "log", "verify", "--dir", d).CombinedOutput()
		out := strings.Join(strings.Fields(string(b)), " ")
		if len(out) > 260 {
			out = out[:260] + "..."
		}
		if err != nil {
			return "FAILS: " + out
		}
		return "passes: " + out
	}
	results := map[string]string{}
	trial := func(what, from, want string, mutate func(d string) string) {
		d := filepath.Join(base, "trial")
		os.RemoveAll(d)
		cpDir(from, d)
		note := mutate(d)
		v := verifyOut(d)
		t := &server{dir: d, tokens: tf, flags: flags, errLog: filepath.Join(base, "trial.err")}
		os.Remove(t.errLog)
		err := startTry(t)
		how := ""
		if err != nil {
			last := ""
			for _, l := range strings.Split(strings.TrimSpace(readFile(t.errLog)), "\n") {
				if strings.TrimSpace(l) != "" {
					last = l
				}
			}
			how = "refused to start: " + last
			if len(how) > 240 {
				how = how[:240] + "..."
			}
		} else {
			cl := t.as(tok["owner"])
			got := stateOf(cl)
			st := cl.status()
			if got == want {
				how = "started; state correct"
			} else {
				how = fmt.Sprintf("started; WRONG state (%d of %d lines differ)", diffLines(got, want), strings.Count(want, "\n"))
			}
			how += fmt.Sprintf("; log_kept_first %v failed_other %v failed_entries %v", st["log_kept_first"], st["failed_other"], st["failed_entries"])
			for _, l := range strings.Split(readFile(t.errLog), "\n") {
				if strings.Contains(l, "torn") || strings.Contains(l, "cutting") {
					how += "; said: " + strings.TrimSpace(l)
				}
			}
			t.stop()
		}
		results[what] = how + " | log verify " + v
		say("%s [%s]\n    start: %s\n    log verify %s", what, note, how, v)
	}

	// rewrite applies f to the entry records of segment p from record index at on; f returns the new
	// body (nil keeps it). Checksums are always recomputed.
	editEntry := func(p string, pick func(recs []lcRec) int, change func(e *raftpb.Entry) bool, fixHash, rechain bool) string {
		b, _ := os.ReadFile(p)
		recs := lcRecords(b)
		at := pick(recs)
		if at < 0 {
			return "no record picked"
		}
		var out []byte
		out = append(out, b[:24]...)
		var prev [32]byte
		havePrev := false
		note := ""
		for i, r := range recs {
			body := r.body
			if r.typ == 1 {
				e := &raftpb.Entry{}
				proto.Unmarshal(body[64:], e)
				ph := [32]byte(body[:32])
				chain := [32]byte(body[32:64])
				if i == at {
					if !change(e) {
						return "change found nothing to edit"
					}
					note = fmt.Sprintf("edited index %d at offset %d of %s", e.GetIndex(), r.off, filepath.Base(p))
					if fixHash {
						ph = sha256.Sum256(e.GetData())
					}
					if rechain && havePrev {
						chain = lcChainNext(prev, e.GetIndex(), e.GetTerm(), ph)
					}
				} else if i > at && rechain && havePrev {
					chain = lcChainNext(prev, e.GetIndex(), e.GetTerm(), ph)
				}
				eb, _ := proto.Marshal(e)
				body = append(append(append([]byte{}, ph[:]...), chain[:]...), eb...)
				prev, havePrev = chain, true
			}
			out = append(out, lcFrame(r.typ, body)...)
		}
		os.WriteFile(p, out, 0o644)
		return note
	}
	// A record in the middle of the segment that holds a workload put, with an image to change.
	midPut := func(recs []lcRec) int {
		var cands []int
		for i, r := range recs {
			if r.typ == 1 && bytes.Contains(r.body, []byte("busybox:aa")) {
				cands = append(cands, i)
			}
		}
		if len(cands) == 0 {
			return -1
		}
		return cands[len(cands)/2]
	}
	swapImage := func(e *raftpb.Entry) bool {
		if !bytes.Contains(e.Data, []byte("busybox:aa")) {
			return false
		}
		e.Data = bytes.Replace(e.Data, []byte("busybox:aa"), []byte("busybox:zz"), 1)
		return true
	}
	lastLive := func(d string) string { l := live(d); return l[len(l)-1] }
	midLive := func(d string) string { l := live(d); return l[len(l)/2] }

	for _, src := range []struct{ name, dir, want string }{{"kill", k, truthK}, {"clean stop", c, truthC}} {
		trial("R1 "+src.name+": middle record of the last segment, one byte flipped (checksum bad)", src.dir, src.want, func(d string) string {
			p := lastLive(d)
			b, _ := os.ReadFile(p)
			r := lcRecords(b)[len(lcRecords(b))/2]
			b[r.off+r.n/2] ^= 0x5a
			os.WriteFile(p, b, 0o644)
			return fmt.Sprintf("offset %d of %s", r.off+r.n/2, filepath.Base(p))
		})
		trial("R2 "+src.name+": a put in the last segment edited, checksum recomputed", src.dir, src.want, func(d string) string {
			return editEntry(lastLive(d), midPut, swapImage, false, false)
		})
		trial("R3 "+src.name+": the same, payload hash recomputed too", src.dir, src.want, func(d string) string {
			return editEntry(lastLive(d), midPut, swapImage, true, false)
		})
		trial("R4 "+src.name+": the same, and the chain recomputed from it to the segment's end", src.dir, src.want, func(d string) string {
			return editEntry(lastLive(d), midPut, swapImage, true, true)
		})
		trial("R5 "+src.name+": the entry's Type set to ConfChange, checksum recomputed", src.dir, src.want, func(d string) string {
			return editEntry(lastLive(d), midPut, func(e *raftpb.Entry) bool { e.Type = raftpb.EntryConfChange.Enum(); return true }, false, false)
		})
		trial("R6 "+src.name+": a whole record removed from the middle of the last segment", src.dir, src.want, func(d string) string {
			p := lastLive(d)
			b, _ := os.ReadFile(p)
			rs := lcRecords(b)
			r := rs[len(rs)/2]
			os.WriteFile(p, append(append([]byte{}, b[:r.off]...), b[r.off+r.n:]...), 0o644)
			return fmt.Sprintf("record type %d at offset %d", r.typ, r.off)
		})
		trial("R7 "+src.name+": a middle live segment, a put edited with hashes and the chain to its end", src.dir, src.want, func(d string) string {
			return editEntry(midLive(d), midPut, swapImage, true, true)
		})
		trial("T1 "+src.name+": the last live segment deleted", src.dir, src.want, func(d string) string {
			p := lastLive(d)
			os.Remove(p)
			return filepath.Base(p)
		})
		trial("T2 "+src.name+": last segment cut at a record boundary, two records short", src.dir, src.want, func(d string) string {
			p := lastLive(d)
			b, _ := os.ReadFile(p)
			rs := lcRecords(b)
			if len(rs) < 3 {
				return "too few records"
			}
			os.Truncate(p, int64(rs[len(rs)-2].off))
			return fmt.Sprintf("%s cut to %d", filepath.Base(p), rs[len(rs)-2].off)
		})
	}
	{
		trial("U1 kill: a put's entry JSON given an unknown field, hashes and chain recomputed", k, truthK, func(d string) string {
			return editEntry(lastLive(d), midPut, func(e *raftpb.Entry) bool {
				i := bytes.IndexByte(e.Data, '{')
				if i < 0 {
					return false
				}
				e.Data = append(append(append([]byte{}, e.Data[:i+1]...), []byte(`"zzunknown":1,`)...), e.Data[i+1:]...)
				return true
			}, true, true)
		})
		trial("U2 kill: a put's kind renamed to an unknown kind, hashes and chain recomputed", k, truthK, func(d string) string {
			return editEntry(lastLive(d), midPut, func(e *raftpb.Entry) bool {
				if !bytes.Contains(e.Data, []byte(`"workload"`)) {
					return false
				}
				e.Data = bytes.Replace(e.Data, []byte(`"workload"`), []byte(`"workloaq"`), 1)
				return true
			}, true, true)
		})
	}
	trial("H1 kill: a sealed segment, one byte flipped", k, truthK, func(d string) string {
		h := sealed(d)
		if len(h) == 0 {
			return "no sealed segment"
		}
		p := h[len(h)/2]
		b, _ := os.ReadFile(p)
		b[len(b)/2] ^= 0x5a
		os.WriteFile(p, b, 0o644)
		return filepath.Base(p)
	})
	trial("H2 kill: a sealed segment, a put edited with hashes and the chain to its end", k, truthK, func(d string) string {
		h := sealed(d)
		if len(h) == 0 {
			return "no sealed segment"
		}
		return editEntry(h[len(h)/2], midPut, swapImage, true, true)
	})
	trial("H3 kill: a middle sealed segment deleted", k, truthK, func(d string) string {
		h := sealed(d)
		if len(h) < 3 {
			return "too few sealed segments"
		}
		os.Remove(h[len(h)/2])
		return filepath.Base(h[len(h)/2])
	})
	trial("H4 kill: the history directory deleted", k, truthK, func(d string) string {
		os.RemoveAll(filepath.Join(d, "raft", "history"))
		return ""
	})
	trial("H5 kill: the history directory's oldest half deleted", k, truthK, func(d string) string {
		h := sealed(d)
		for _, p := range h[:len(h)/2] {
			os.Remove(p)
		}
		return fmt.Sprintf("%d of %d", len(h)/2, len(h))
	})
	for what, how := range results {
		if strings.Contains(how, "started;") && strings.Contains(how, "log verify passes") && !strings.HasPrefix(what, "T") {
			broke(&ok, "%s: silent: %s", what, how)
		}
		if strings.Contains(how, "WRONG") {
			broke(&ok, "%s: %s", what, how)
		}
	}
	return ok
}
