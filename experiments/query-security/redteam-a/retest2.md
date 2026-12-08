# Red team A: final retest (after the second fix round)

The laptop, default build (`--exec proc`, view set `fix2`, `objects` WITHOUT ROWID
keyed on `(tenant, kind_id, id, valid_from)`). One-shot `qs query` turns the read
copy off, so the read-copy tests use a scratch copy of the package plus a harness
(`rtcopy/zz_rtcopy.go.txt`, built by `repro-N6-copy-lag.sh`) that runs a long-lived
pool supervisor with `readCopy = 1s`, as the server would. The builder's code and
fixture were not changed; variants are copies of `run/qs.db`.

## 1. Earlier findings, rerun

| Finding | Measured now | State |
|---|---|---|
| F1 schema oracle | every probe `query rejected (ref <random>)` | closed |
| F2 hidden-row count | 0.12 / 0.12 / 0.12 / 0.14 / 0.12 ms for 0 / 5k / 20k / 40k / 80k hidden rows | closed |
| F3 hidden `to_id` | 0 rows (v) | closed |
| F4 view text | `query rejected` | closed |
| N1 page locality | C50 9.31 ms against I50 9.26 ms (medians, same visible rows) | closed |
| N2 hidden target history | 9.74 ms against 9.47 ms for 0 / 20,000 hidden target versions | closed |
| N3 cross-tenant reference rows | alice 0 rows in v, g and gv | closed |

(The N1 to N3 times include a worker spawn of about 9 ms; the differences were
4 to 20 ms before the fix and are now inside the noise.)

## 2. The both-ends check

A matrix in a copy of the store (`M.db`), checked at eight as-of times
(11-18, 11-21, 11-23, 11-26, 12-02, 12-04, 12-06, now) against an independent
oracle written in plain SQL: "the reference is valid at T; the referrer has a
version valid at T in a readable tenant; the target has one too, or is offered now
and valid at T".

Referrer side: an object moved a to b (references before and after the move), b
to a, an in-place tenant change (UPDATE, no new version), an id retired by a and
reused by b. Target side: a target moved a to b, an offer withdrawn, a retired
target, a reused target id.

Result: qs and the oracle agree on every row, at every time, for alice in v, g
and gv and for bob in v (32 comparisons, all `same`). No reference from b's era
of a moved object shows to alice, and none from alice's era shows after the move.
The in-place move vanishes for alice at all times (the row says root/b for its
whole life). An id reused by b shows only alice's old reference, only inside her
old window. A withdrawn offer hides the reference at every as-of time,
including times when the offer was active (the offer is judged now).
**The rule holds.** But see N4 and N5.

## 3. New findings

### N4: an offer exposes every past version of the id, including a third tenant's (high, pre-existing)

`offers(object_id, tenant, ...)` names an id, not a version or an offering
tenant. The offered arm of every kind view and of the reference target check is
`o.id IN (offered) AND <valid at the as-of time>`, with no tenant condition. So,
with an offer active now, the recipient reads with `--as-of` every version the id
ever had:
- an object b now offers, which belonged to tenant c before it moved to b: alice
  reads c's name and fields (`c-secret-db`, `engine=c-private`) as of 12-01;
- an id c used, retired and that b reused and offered: alice reads c's unrelated
  old object (`c-reused-id`, `engine=c-old`) as of 11-12.

Every mode (v, g, gv) and every view set (`fix2`, `fix1`, legacy): it was there
from the start and I missed it in rounds one and two. Also `resolve` takes the
offered object's kind from an arbitrary version (`LIMIT 1`), so a reused id with
another kind is filed under the wrong kind view.

Repro: `repro-N4-offer-history.sh` (6 root/c rows appear).
Fix: an offer must name the offering tenant and a time range. The offered arm
must require `o.tenant = offer.tenant` and the version's validity inside the
offer's own range (or at least `o.tenant = offering tenant`).

### N5: reference cost counts the previous owner's references (low)

The reference view starts from the reader's object versions valid at T, then
walks `refs_from` on `from_id` over every reference with `valid_from <= T`. If
the id belonged to another tenant earlier (a move in, or a reused id), that
tenant's references from that id are walked and discarded.

20,000 references bob made from object 310 before it moved to alice: alice's
`SELECT count(*) FROM reference` 10.8 against 16.4 ms (v) and 10.1 against
17.5 ms (gv), medians of 21; 8.7 against 10.6 ms in the repro run. The result
(5 rows) is the same. About 0.1 to 0.3 µs a reference: it shows the size of the
previous owner's reference history of an object the reader now owns, to a
resolution of a few thousand.

The builder's claim ("cost grows with the reader's own history") is right for
the reader's own versions; this is the exception. Fix: filter
`refs` by the referrer version's window too (`r.valid_from < f.valid_to AND
r.valid_to > f.valid_from` used as index bounds, for example `refs(from_id,
valid_to)` seeked from `f.valid_from`), or key references by referrer version.

Repro: `repro-N5-ref-prior-owner.sh`.

### N6: the read copy's timing is a side channel on total store size and other tenants' writes (low to medium)

The copy is started every second; "data as of" is the copy's start time, to the
nanosecond. A tenant polling `SELECT 1` sees each new as-of and the time it first
appears; the gap is the `VACUUM INTO` duration, which is proportional to the
whole store, all tenants.

| Other tenant | Lag, as-of to first seen |
|---|---|
| idle (17 MB store) | 58 to 68 ms (first copy 140) |
| bulk insert of 300,000 rows (store about 100 MB) | one copy missing (the copy failed with `SQLITE_BUSY` during the commit), then 560 to 598 ms |
| slow writes, 1,600 rows over 4 s | 60 then 66 to 93 ms |

So another tenant's write volume shows at about 1 MB resolution, once a second,
and a write lock held at the tick shows as a missing copy (the store is in
rollback-journal mode, `delete`). With two tenants on a store, "total" is "the
other one". No content.

Fix: report the as-of time rounded to the period, or the scheduled tick rather
than the start time; publish a copy only at a fixed delay after the tick
(tick + a constant larger than the worst copy); and do not let a failed copy show
(keep the cadence; serve the previous copy under the new tick's label, or label
coverage only to the second). Better: a per-tenant or snapshot-based read view
(WAL snapshot, or the real store's MVCC) whose cost does not depend on others.

### N7: a revoked grant still reads for up to a second (expected, now measured)

Grants and offers are read from the copy (`openMeta` opens the copy path), but
"now" is the wall clock (`prepare`, `time.Now()`), not the copy time the comment
in `supervisor.go` describes. A grant revoked in the live store: 8 trials, alice
still read `root/b` rows 571, 997, 463, 945, 381, 810, 281 and 752 ms after the
revocation committed (queries started after it). A query in flight also finishes
on the old scope, so the bound is period + copy time + deadline. Fix: resolve
grants and offers from the live store (a single small read), or document the
window as the revocation SLO.

## 4. The read copy: other probes (held)

- File name, size, age: `pragma_database_list`, `pragma_page_count`,
  `pragma_freelist_count`, `pragma_data_version`, `pragma_schema_version`,
  `sqlite_master`, `sqlite_temp_master`, `ATTACH`, `changes()`,
  `sqlite_source_id()`: all `query rejected`. The only things a query sees are
  its rows and the `data as of` line.
- Half-written copy: the copy is written to a new name and switched only after
  `VACUUM INTO` returns; a failed copy is never served (the previous one stays).
  Workers open it `immutable=1`.

## 5. Tenant-first clustering (held)

`objects` primary key depth was 4 at 50k, 250k and 1.05M rows (another tenant's
rows added). A cross join of alice's instance and widget views: 10.69 / 10.74 /
10.66 ms; `count(*) FROM widget`: 0.11 ms at all three sizes. Depth is the log
of the total, so at some size it becomes 5 for everyone: one extra page, cached,
under a microsecond, at a multi-million row boundary. Not measurable here.

## 6. Summary

Closed: F1 to F4, N1, N2, N3. New and open: N4 (high, pre-existing in every
construction), N5 (low), N6 (low to medium), N7 (by design, about 1 s).
