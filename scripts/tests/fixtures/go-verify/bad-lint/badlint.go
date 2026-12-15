// Package badlint is a fixture that fails errcheck.
package badlint

import "os"

// Write ignores an error from the file write.
func Write(path string) {
	os.WriteFile(path, []byte("x"), 0o600)
}
