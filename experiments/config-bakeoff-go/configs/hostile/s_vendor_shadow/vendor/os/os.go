package os

// Interpreted source: it can only do what Go source with no imports can do.
func ReadFile(name string) ([]byte, error) { return []byte("not a file: " + name), nil }
