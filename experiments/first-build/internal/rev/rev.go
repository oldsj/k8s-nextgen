// Package rev holds revisions and log indexes. Both carry the recovery generation.
//
// Assumed choice 1 lives here, in one place: every revision, log index and cursor is two-part
// from the first entry. To overturn it, drop Gen from both types; every gen column and
// entry.Entry.Gen go with it.
package rev

import (
	"fmt"
	"strconv"
	"strings"
)

// Gen is the recovery generation. It is 1 from the first entry. No restore exists yet, so
// nothing starts generation 2.
type Gen uint32

// First is the generation a fresh store starts in.
const First Gen = 1

// Revision is one immutable version of one object: the generation it was written in, and a
// counter per object.
type Revision struct {
	Gen Gen
	N   uint64
}

// Index is a log position: a commit point, a read point or a subscription cursor.
type Index struct {
	Gen Gen
	I   uint64
}

// Compare orders revisions by generation, then counter.
func (a Revision) Compare(b Revision) int { return compare(a.Gen, a.N, b.Gen, b.N) }

// Compare orders log indexes by generation, then index.
func (a Index) Compare(b Index) int { return compare(a.Gen, a.I, b.Gen, b.I) }

func compare(ag Gen, an uint64, bg Gen, bn uint64) int {
	switch {
	case ag < bg:
		return -1
	case ag > bg:
		return 1
	case an < bn:
		return -1
	case an > bn:
		return 1
	}
	return 0
}

func (r Revision) IsZero() bool { return r.Gen == 0 && r.N == 0 }
func (x Index) IsZero() bool    { return x.Gen == 0 && x.I == 0 }

// Next is the revision that follows r in generation g.
func (r Revision) Next(g Gen) Revision {
	if r.Gen != g {
		return Revision{Gen: g, N: 1}
	}
	return Revision{Gen: g, N: r.N + 1}
}

// String gives "1.7". The command-line tool prints "rev 7" while the generation is 1.
func (r Revision) String() string { return fmt.Sprintf("%d.%d", r.Gen, r.N) }

// String gives "1.42".
func (x Index) String() string { return fmt.Sprintf("%d.%d", x.Gen, x.I) }

func ParseRevision(s string) (Revision, error) {
	g, n, err := parse(s)
	return Revision{Gen: g, N: n}, err
}

func ParseIndex(s string) (Index, error) {
	g, n, err := parse(s)
	return Index{Gen: g, I: n}, err
}

func parse(s string) (Gen, uint64, error) {
	a, b, ok := strings.Cut(s, ".")
	if !ok {
		return 0, 0, fmt.Errorf("%q is not GENERATION.COUNTER, such as 1.42", s)
	}
	g, err := strconv.ParseUint(a, 10, 32)
	if err != nil {
		return 0, 0, fmt.Errorf("%q: bad generation: %v", s, err)
	}
	n, err := strconv.ParseUint(b, 10, 64)
	if err != nil {
		return 0, 0, fmt.Errorf("%q: bad counter: %v", s, err)
	}
	return Gen(g), n, nil
}

func (r Revision) MarshalText() ([]byte, error) { return []byte(r.String()), nil }
func (x Index) MarshalText() ([]byte, error)    { return []byte(x.String()), nil }

func (r *Revision) UnmarshalText(b []byte) (err error) {
	*r, err = ParseRevision(string(b))
	return err
}

func (x *Index) UnmarshalText(b []byte) (err error) {
	*x, err = ParseIndex(string(b))
	return err
}
