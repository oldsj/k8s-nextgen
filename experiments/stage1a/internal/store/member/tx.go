package member

import (
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"unicode"

	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
)

// Tx is an applier's only handle on the database, valid during one Apply.
type Tx interface {
	Exec(query string, args ...any) error
	QueryRow(query string, args ...any) Row
}

// Row is one row of a query; *sql.Row satisfies it.
type Row interface{ Scan(dest ...any) error }

// ErrNoRows is what Row.Scan returns when the query found no row.
var ErrNoRows = sql.ErrNoRows

// refused are the statements that would end, split or widen the apply
// loop's transaction, or change the connection under it.
var refused = []string{"BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE", "ATTACH", "DETACH", "PRAGMA", "VACUUM"}

// txn wraps the apply loop's transaction for one Apply. The driver runs
// every statement in one Exec string, so "INSERT ...; COMMIT" would commit
// the batch: a statement with a ';' before its end is refused.
type txn struct {
	tx    *sql.Tx
	live  bool
	fault error  // the first error that was the storage's, not the statement's
	rows  []*row // rows not yet scanned hold the transaction open
}

func (t *txn) Exec(query string, args ...any) error {
	if err := t.check(query); err != nil {
		return err
	}
	_, err := t.tx.Exec(query, args...)
	t.note(err)
	return err
}

func (t *txn) QueryRow(query string, args ...any) Row {
	if err := t.check(query); err != nil {
		return errRow{err}
	}
	r := &row{r: t.tx.QueryRow(query, args...), t: t}
	t.rows = append(t.rows, r)
	return r
}

// end makes the handle dead and closes rows the applier left unscanned,
// which would otherwise keep the transaction from committing.
func (t *txn) end() {
	t.live = false
	for _, r := range t.rows {
		if !r.scanned {
			r.r.Scan() // too few destinations: an error, but it closes the row
		}
	}
	t.rows = nil
}

func (t *txn) check(query string) error {
	if !t.live {
		return errors.New("member: Tx used after Apply returned")
	}
	q := strings.TrimRight(skipComments(query), " \t\r\n;")
	if strings.Contains(q, ";") {
		return errors.New("member: one statement per call: ';' before the end")
	}
	kw := q
	if i := strings.IndexFunc(q, func(r rune) bool { return !unicode.IsLetter(r) }); i >= 0 {
		kw = q[:i]
	}
	kw = strings.ToUpper(kw)
	for _, r := range refused {
		if kw == r {
			return fmt.Errorf("member: %s is the apply loop's, not the applier's", r)
		}
	}
	return nil
}

func (t *txn) note(err error) {
	if t.fault == nil && err != nil && sqlite.IsFault(err) {
		t.fault = err
	}
}

type row struct {
	r       *sql.Row
	t       *txn
	scanned bool
}

func (r *row) Scan(dest ...any) error {
	r.scanned = true
	err := r.r.Scan(dest...)
	r.t.note(err)
	return err
}

type errRow struct{ err error }

func (r errRow) Scan(...any) error { return r.err }

// skipComments drops leading white space and SQL comments.
func skipComments(q string) string {
	for {
		q = strings.TrimLeft(q, " \t\r\n")
		switch {
		case strings.HasPrefix(q, "--"):
			i := strings.IndexByte(q, '\n')
			if i < 0 {
				return ""
			}
			q = q[i+1:]
		case strings.HasPrefix(q, "/*"):
			i := strings.Index(q, "*/")
			if i < 0 {
				return ""
			}
			q = q[i+2:]
		default:
			return q
		}
	}
}
