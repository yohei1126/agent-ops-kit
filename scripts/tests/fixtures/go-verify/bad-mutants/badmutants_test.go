package badmutants

import "testing"

func TestAddOne(t *testing.T) {
	// The call covers the function but asserts nothing about its result.
	_ = AddOne(1)
}
