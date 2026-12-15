// Package badvet is a fixture that fails go vet.
package badvet

import "fmt"

// Describe formats a value incorrectly.
func Describe() string {
	return fmt.Sprintf("%d", "not-a-number")
}
