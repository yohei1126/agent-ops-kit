package badtest

import "testing"

func TestInc(t *testing.T) {
	if got := Inc(1); got != 3 {
		t.Fatalf("Inc(1) = %d, want 3", got)
	}
}
