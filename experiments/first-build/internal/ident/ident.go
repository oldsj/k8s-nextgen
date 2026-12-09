// Package ident holds identities: their format, generation and text form.
//
// One format names objects, kind revisions, tenants, changesets, approvals and request IDs:
// 128 bits in the RFC 9562 version 7 layout. That is a 48-bit Unix time in milliseconds from
// the leader's clock, the version and variant bits, and 74 random bits. An identity reveals
// when it was made, to the millisecond, and nothing about tenant, name, count or rate.
// Nothing orders identities: a clock step back costs only index locality, and uniqueness
// rests on the random bits.
package ident

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"time"
)

type ID [16]byte

// New makes an identity from the clock and crypto/rand. It keeps no counter and gives no
// monotonic guarantee.
func New() ID {
	var id ID
	ms := uint64(time.Now().UnixMilli())
	for i := 0; i < 6; i++ {
		id[i] = byte(ms >> (40 - 8*i))
	}
	rand.Read(id[6:])         // never returns an error since Go 1.24
	id[6] = id[6]&0x0f | 0x70 // version 7
	id[8] = id[8]&0x3f | 0x80 // variant 10
	return id
}

// Parse reads the hyphenated 36-character form.
func Parse(s string) (ID, error) {
	var id ID
	if len(s) != 36 || s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
		return id, fmt.Errorf("%q is not an identity (8-4-4-4-12 hexadecimal digits)", s)
	}
	h := s[0:8] + s[9:13] + s[14:18] + s[19:23] + s[24:36]
	if _, err := hex.Decode(id[:], []byte(h)); err != nil {
		return ID{}, fmt.Errorf("%q is not an identity: %v", s, err)
	}
	return id, nil
}

func (id ID) String() string {
	h := hex.EncodeToString(id[:])
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

func (id ID) IsZero() bool { return id == ID{} }

// Time is what the identity reveals: when it was made.
func (id ID) Time() time.Time {
	var ms uint64
	for i := 0; i < 6; i++ {
		ms = ms<<8 | uint64(id[i])
	}
	return time.UnixMilli(int64(ms))
}

// Compare orders identities by their bytes. Request IDs are ordered this way.
func (id ID) Compare(o ID) int {
	for i := range id {
		if id[i] != o[i] {
			if id[i] < o[i] {
				return -1
			}
			return 1
		}
	}
	return 0
}

func (id ID) MarshalText() ([]byte, error) { return []byte(id.String()), nil }

func (id *ID) UnmarshalText(b []byte) (err error) {
	*id, err = Parse(string(b))
	return err
}

// Scan reads an identity from a database column: 16 bytes, or NULL for the zero identity.
func (id *ID) Scan(src any) error {
	switch b := src.(type) {
	case nil:
		*id = ID{}
		return nil
	case []byte:
		if len(b) != len(id) {
			return fmt.Errorf("ident: %d bytes, not %d", len(b), len(id))
		}
		copy(id[:], b)
		return nil
	}
	return fmt.Errorf("ident: cannot scan %T", src)
}
