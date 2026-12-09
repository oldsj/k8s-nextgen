package member

import (
	"database/sql"

	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
)

// FileReader reads a store's database file beside or without a running member, for a debug
// command: one query-only connection, so nothing is written to the file.
type FileReader struct{ db *sql.DB }

// ReadFile opens the database at path for reading only.
func ReadFile(path string) (*FileReader, error) {
	db, err := sqlite.OpenReader(path, 1)
	if err != nil {
		return nil, err
	}
	return &FileReader{db: db}, nil
}

func (f *FileReader) Query(q string, args ...any) (Rows, error) { return f.db.Query(q, args...) }
func (f *FileReader) QueryRow(q string, args ...any) Row        { return f.db.QueryRow(q, args...) }
func (f *FileReader) Close() error                              { return f.db.Close() }
