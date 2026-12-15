package good

import (
	"testing"

	"pgregory.net/rapid"
)

func TestClampAddExhaustive(t *testing.T) {
	for a := uint8(0); ; a++ {
		for b := uint8(0); ; b++ {
			want := uint16(a) + uint16(b)
			if want > 255 {
				want = 255
			}
			if got := ClampAdd(a, b); uint16(got) != want {
				t.Fatalf("ClampAdd(%d, %d) = %d, want %d", a, b, got, want)
			}
			if b == 255 {
				break
			}
		}
		if a == 255 {
			break
		}
	}
}

func TestIsEvenExhaustive(t *testing.T) {
	for n := uint8(0); ; n++ {
		want := n%2 == 0
		if got := IsEven(n); got != want {
			t.Fatalf("IsEven(%d) = %t, want %t", n, got, want)
		}
		if n == 255 {
			break
		}
	}
}

func TestClampAddRapid(t *testing.T) {
	rapid.Check(t, func(t *rapid.T) {
		a := rapid.Uint8().Draw(t, "a")
		b := rapid.Uint8().Draw(t, "b")
		got := ClampAdd(a, b)
		if got < a || got < b {
			t.Fatalf("ClampAdd(%d, %d) shrank to %d", a, b, got)
		}
	})
}

func FuzzClampAdd(f *testing.F) {
	f.Add(uint8(1), uint8(2))
	f.Add(uint8(255), uint8(1))
	f.Fuzz(func(t *testing.T, a, b uint8) {
		got := ClampAdd(a, b)
		if got < a || got < b {
			t.Fatalf("ClampAdd(%d, %d) shrank to %d", a, b, got)
		}
	})
}
