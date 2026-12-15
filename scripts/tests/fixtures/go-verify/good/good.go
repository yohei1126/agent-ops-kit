// Package good is a fixture that passes every verification stage.
package good

// ClampAdd adds two bytes and stops at the maximum.
func ClampAdd(a, b uint8) uint8 {
	sum := uint16(a) + uint16(b)
	if sum >= 256 {
		return 255
	}
	return uint8(sum)
}

// IsEven reports whether a byte is even.
func IsEven(n uint8) bool {
	return n&1 == 0
}
