#!/usr/bin/env python3
"""Decompose per-entry latency from a storespike trace (leader side).
usage: decompose.py TRACE.csv [--skip SECONDS] [--thr MS]
Segments (ms), in pipeline order:
  gen      intended send time -> entry built by a sender goroutine (open-loop generator lateness)
  enc      JSON encoding of the entry
  toraft   encoded -> raft loop picks up the Ready holding it (Propose plus waiting for the raft loop, which may be in an fsync)
  fsync    leader log append + fsync for that Ready
  repl     after the leader fsync -> the Ready that reports it committed (single member: the next loop turn;
           three members: send, follower fsync, ack, and the leader loop finishing whatever it was doing)
  topush   commit Ready received -> handed to the apply channel (harness: after that Ready's own fsync)
  applyq   waiting in the apply channel behind earlier SQLite transactions
  exec     statements of the apply transaction (incl. JSON decode of the batch)
  commit   SQLite COMMIT (with the writer's autocheckpoint inside it when ckpt=bg)
  ckpt     explicit checkpoint run by the apply goroutine after COMMIT (ckpt=app)
  post     after commit/checkpoint -> latency recorded
"""
import csv, sys, statistics as st
args = sys.argv[1:]
path = args[0]
skip = float(args[args.index('--skip')+1]) if '--skip' in args else 5.0
thr = float(args[args.index('--thr')+1]) if '--thr' in args else 50.0
rows = []
with open(path) as f:
    r = csv.DictReader(f)
    for x in r:
        try:
            rows.append({k: int(v) for k, v in x.items()})
        except (ValueError, TypeError):
            pass  # a torn last line
if not rows:
    print("empty"); sys.exit()
t_start = min(x['t0'] for x in rows)
rows = [x for x in rows if x['t0'] - t_start >= skip*1e9 and x['mk'] > 0 and x['ready'] > 0]
segs = ['gen','enc','toraft','fsync','repl','topush','applyq','exec','commit','ckpt','post']
def seg(x):
    ms = lambda a, b: (x[b]-x[a])/1e6
    return {'gen': ms('t0','mk'), 'enc': ms('mk','enc'), 'toraft': ms('enc','ready'), 'fsync': ms('ready','saved'),
            'repl': ms('saved','commit'), 'topush': ms('commit','pushed'), 'applyq': ms('pushed','deq'),
            'exec': ms('deq','execd'), 'commit': ms('execd','committed'), 'ckpt': ms('committed','ckpt_done'),
            'post': ms('ckpt_done','done')}
S = [seg(x) for x in rows]
tot = [(x['done']-x['t0'])/1e6 for x in rows]
rc = [(x['commit']-x['t0'])/1e6 for x in rows]
def q(v, p):
    v = sorted(v); return v[min(len(v)-1, int(p*(len(v)-1)))]
n = len(rows)
print(f"{path}: {n} decisions after skipping {skip:.0f}s")
print(f"applied latency  p50 {q(tot,.5):7.1f}  p99 {q(tot,.99):7.1f}  p99.9 {q(tot,.999):7.1f}  max {max(tot):7.1f} ms")
print(f"raft-commit lat. p50 {q(rc,.5):7.1f}  p99 {q(rc,.99):7.1f}  p99.9 {q(rc,.999):7.1f}  max {max(rc):7.1f} ms   (intended send -> committed in raft, before apply)")
p99 = q(tot, .99)
tail = [s for s, t in zip(S, tot) if t >= p99]
print(f"\nsegment     p50     p99     max   mean | mean in slowest 1% (>= {p99:.0f} ms)  share")
tm = sum(sum(s.values()) for s in tail)/len(tail)
for k in segs:
    v = [s[k] for s in S]
    mt = st.mean(s[k] for s in tail)
    print(f"{k:8s} {q(v,.5):7.2f} {q(v,.99):7.1f} {max(v):7.1f} {st.mean(v):6.2f} | {mt:8.1f} ms  {100*mt/tm:5.1f}%")
# batches
rb = [x['ready_batch'] for x in rows]; ab = [x['batch'] for x in rows]
# per-fsync batch sizes (one sample per Ready, not per entry)
readys = {}
for x in rows: readys[x['ready']] = (x['ready_batch'], (x['saved']-x['ready'])/1e6)
batches = {}
for x in rows: batches[x['deq']] = (x['batch'], (x['execd']-x['deq'])/1e6, (x['committed']-x['execd'])/1e6, (x['ckpt_done']-x['committed'])/1e6, x['ckpt_ran'], x['decoded']/1e6)
rbs = [v[0] for v in readys.values()]; abs_ = [v[0] for v in batches.values()]
print(f"\nentries per raft fsync (per Ready): n={len(rbs)} p50 {q(rbs,.5)} p90 {q(rbs,.9)} p99 {q(rbs,.99)} max {max(rbs)}")
print(f"entries per SQLite apply tx      : n={len(abs_)} p50 {q(abs_,.5)} p90 {q(abs_,.9)} p99 {q(abs_,.99)} max {max(abs_)}")
cm = [v[2] for v in batches.values()]; ex = [v[1] for v in batches.values()]; dec = [v[5] for v in batches.values()]
print(f"per apply tx: exec p50 {q(ex,.5):.1f} p99 {q(ex,.99):.1f} max {max(ex):.1f}; COMMIT p50 {q(cm,.5):.2f} p99 {q(cm,.99):.1f} max {max(cm):.1f}; JSON decode p99 {q(dec,.99):.2f} max {max(dec):.2f} ms")
ck = [v[3] for v in batches.values() if v[4]]
if ck: print(f"explicit checkpoints: {len(ck)} ({len(ck)/len(batches)*100:.1f}% of tx), p50 {q(ck,.5):.1f} p99 {q(ck,.99):.1f} max {max(ck):.1f} ms")
fs = [v[1] for v in readys.values()]
print(f"raft fsync per Ready: p50 {q(fs,.5):.2f} p99 {q(fs,.99):.1f} max {max(fs):.1f} ms")
# stalls: merge slow decisions whose [t0, done] intervals overlap
slow = sorted(((x['t0'], x['done'], i) for i, (x, t) in enumerate(zip(rows, tot)) if t > thr))
ep = []
for a, b, i in slow:
    if ep and a <= ep[-1][1]:
        ep[-1][1] = max(ep[-1][1], b); ep[-1][2].append(i)
    else:
        ep.append([a, b, [i]])
dur = len(set(int((x['t0']-t_start)/1e9) for x in rows)) or 1
print(f"\nstalls (decisions over {thr:.0f} ms, overlapping intervals merged): {len(ep)} episodes, {len(slow)} slow decisions ({100*len(slow)/n:.2f}%) over {dur} s")
if ep:
    lens = sorted(((b-a)/1e6, len(ix), a, ix) for a, b, ix in ep)
    print("  episode length ms: p50 %.0f  p90 %.0f  max %.0f;  decisions per episode p50 %d max %d" % (
        q([l[0] for l in lens], .5), q([l[0] for l in lens], .9), lens[-1][0], q([l[1] for l in lens], .5), max(l[1] for l in lens)))
    print("  ten longest: length ms, decisions, worst decision ms, dominant segment of its worst decision (ms), at s")
    for L, c, a, ix in lens[-10:][::-1]:
        w = max(ix, key=lambda i: tot[i]); s = S[w]; k = max(s, key=s.get)
        # the single longest operation the worst decision waited for
        print(f"    {L:7.0f} {c:6d} {tot[w]:7.0f}   {k}={s[k]:.0f}  (fsync {s['fsync']:.0f}, repl {s['repl']:.0f}, applyq {s['applyq']:.0f}, exec {s['exec']:.0f}, commit {s['commit']:.0f}, ckpt {s['ckpt']:.0f})  at {(a-t_start)/1e9:.1f}")
    # what share of slow decisions sit in the 5 largest episodes
    big = sorted(ep, key=lambda e: -len(e[2]))
    print("  share of slow decisions in the largest 1/5/20 episodes: %.0f%% / %.0f%% / %.0f%%" % tuple(
        100*sum(len(e[2]) for e in big[:k])/len(slow) for k in (1, 5, 20)))
