package store

import (
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
)

func RandHex(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return hex.EncodeToString(b)
}

// NewID makes an object identity: obj_ + 16 hex chars.
func NewID() string { return "obj_" + RandHex(8) }

type Object struct {
	ID        string          `json:"id"`
	Tenant    string          `json:"tenant"`
	Kind      string          `json:"kind"`
	Class     string          `json:"class"`
	Name      string          `json:"name"`
	Revision  int             `json:"revision"`
	BelongsTo string          `json:"belongs_to,omitempty"`
	Fields    json.RawMessage `json:"fields"`
	Writer    string          `json:"writer"`
	Changeset string          `json:"changeset"`
	LogIndex  uint64          `json:"log_index"`
	Retired   bool            `json:"retired"`
	KindRev   int             `json:"kind_rev"`
}

const objCols = `id, tenant, kind, class, name, revision, coalesce(belongs_to,''), fields, writer, coalesce(changeset,''), log_index, retired, kind_rev`

func scanObjs(rows *sql.Rows, err error) ([]Object, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Object
	for rows.Next() {
		var o Object
		var f string
		if err := rows.Scan(&o.ID, &o.Tenant, &o.Kind, &o.Class, &o.Name, &o.Revision, &o.BelongsTo, &f, &o.Writer, &o.Changeset, &o.LogIndex, &o.Retired, &o.KindRev); err != nil {
			return nil, err
		}
		o.Fields = json.RawMessage(f)
		out = append(out, o)
	}
	return out, rows.Err()
}

// Query returns objects matching a WHERE clause.
func (s *Store) Query(where string, args ...any) ([]Object, error) {
	return scanObjs(s.DB.Query(`SELECT `+objCols+` FROM objects WHERE `+where+` ORDER BY log_index, id`, args...))
}

// One returns the first object matching, or nil.
func (s *Store) One(where string, args ...any) (*Object, error) {
	objs, err := s.Query(where, args...)
	if err != nil || len(objs) == 0 {
		return nil, err
	}
	return &objs[0], nil
}

// Declared returns the live declared object of a kind and name.
func (s *Store) Declared(tenant, kind, name string) (*Object, error) {
	return s.One(`tenant=? AND kind=? AND name=? AND class='declared' AND retired=0`, tenant, kind, name)
}
