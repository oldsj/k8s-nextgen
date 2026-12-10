#!/bin/bash
# The controller model, slice 2, the plan's attack 7: a read that is not declared but works.
# The declared view (internal/view/declared.go) wraps some of the store view's reads and
# leaves out the fields a controller did not declare. This script takes a second binary,
# built from this tree with verify/attack/controllers-slice2-view.patch applied: its
# controller:instances, for a workload named peek, reads workload.ready_within (a field it
# did not declare) four ways, and logs what each read gave.
#
#   (cd a scratch copy of experiments/first-build && patch -p0 <verify/attack/controllers-slice2-view.patch && go build -o /tmp/nextgen-view ./cmd/nextgen)
#   NEXTGEN_VIEW=/path/to/nextgen-view W=/empty/dir bash verify/attack/controllers-slice2-view.sh
#
# V0. The control: through the view's own ObjectByID the field reads as absent, and the
#     invocation fails with C0101.
# V1. The same field through ObjectAsOf, V2 through ListAsOf: HELD if it reads as absent.
# V3. Where(workload, "ready_within", "45s"): a query on the field's value. HELD if it
#     finds nothing or is reported.
: "${NEXTGEN_VIEW:?give NEXTGEN_VIEW, a binary built with controllers-slice2-view.patch}"
NEXTGEN=$NEXTGEN_VIEW
. "$(dirname "$0")/controllers-slice2-common.sh"
B=$W/v
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
cs demo "{\"op\": \"put\", \"kind\": \"workload\", \"name\": \"peek\", \"fields\": {$IMG, \"ready_within\": \"45s\"}}"
sleep 3
m() { grep -h "MUT $1" "$B.out" "$B.err" | head -1 | sed 's/.*MUT //'; }
c0101=$(grep -h 'C0101' "$B.out" "$B.err" | head -1 | sed 's/^[0-9:. ]*//' | cut -c1-220)
note "the server's log: $c0101"
note "undeclared_reads $(fig undeclared_reads); peek has $(nx list instance --tenant demo; say "$OUT" | grep -c peek) instances"
case $(m "through the view's own ObjectByID") in *'reads 0 ms'*) held "V0 through the view the field reads as absent: $(m "through the view's own ObjectByID")" ;; *) bad "V0 $(m "through the view's own ObjectByID")" ;; esac
case $c0101 in *"read workload.ready_within"*) held "V0 the invocation is failed with C0101 naming workload.ready_within" ;; *) bad "V0 no C0101 for workload.ready_within" ;; esac
for how in ObjectAsOf ListAsOf; do
	case $(m "by $how") in *'reads 0 ms'*) held "$how: the undeclared field reads as absent" ;; "") note "$how: no line logged" ;; *) bad "$how gives a controller a field it did not declare: $(m "by $how")" ;; esac
done
case $(m "by Where") in "0 workloads"*) held "Where on an undeclared field finds nothing" ;; "") note "Where: no line logged" ;; *) bad "Where answers a query on a field the controller did not declare: $(m "by Where")" ;; esac
stopfake; stop
summary
