package member

import (
	"context"
	"database/sql"
	"fmt"
)

// Rows is the result of ReadTx.Query; *sql.Rows satisfies it.
type Rows interface {
	Next() bool
	Scan(dest ...any) error
	Err() error
	Close() error
}

// ReadTx is a read-only transaction on the reader pool. Its snapshot is
// pinned by its first statement, which reads the applied index, so every
// read in it sees the database as of Applied().
type ReadTx struct {
	tx      *sql.Tx
	ctx     context.Context
	applied uint64
}

// Read opens a read-only transaction on the reader pool. Cancelling ctx
// interrupts a running statement; the connection is then discarded, and its
// replacement parses the schema again.
func (m *Member) Read(ctx context.Context) (*ReadTx, error) {
	// None begins once Close has begun: Close waits for the open ones to end (member.go).
	m.mu.Lock()
	closed := m.closed
	m.mu.Unlock()
	if closed {
		return nil, ErrClosed
	}
	tx, err := m.readers.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	r := &ReadTx{tx: tx, ctx: ctx}
	if err := tx.QueryRowContext(ctx, `SELECT applied_index FROM store_meta WHERE id = 1`).Scan(&r.applied); err != nil {
		tx.Rollback()
		return nil, fmt.Errorf("member: read: %w", err)
	}
	return r, nil
}

// Applied is the applied index the snapshot holds.
func (r *ReadTx) Applied() uint64 { return r.applied }

func (r *ReadTx) Query(q string, args ...any) (Rows, error) {
	return r.tx.QueryContext(r.ctx, q, args...)
}

func (r *ReadTx) QueryRow(q string, args ...any) Row {
	return r.tx.QueryRowContext(r.ctx, q, args...)
}

// Close ends the transaction. It writes nothing, so there is nothing to commit.
func (r *ReadTx) Close() error { return r.tx.Rollback() }
