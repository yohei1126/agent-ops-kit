//! Fixture that passes every verification stage.

/// Adds two bytes and stops at the maximum.
pub fn clamp_add(a: u8, b: u8) -> u8 {
    a.saturating_add(b)
}

/// Tells whether a number is even.
pub fn is_even(n: u32) -> bool {
    n & 1 == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clamp_add_adds_and_clamps() {
        assert_eq!(clamp_add(1, 2), 3);
        assert_eq!(clamp_add(250, 10), 255);
        assert_eq!(clamp_add(0, 0), 0);
    }

    #[test]
    fn is_even_matches_parity() {
        assert!(is_even(0));
        assert!(is_even(2));
        assert!(!is_even(3));
    }

    // proptest needs file access that Miri's default isolation blocks.
    #[cfg(not(miri))]
    mod props {
        use super::*;
        use proptest::prelude::*;

        proptest! {
            #[test]
            fn clamp_add_never_shrinks(a in any::<u8>(), b in any::<u8>()) {
                prop_assert!(clamp_add(a, b) >= a.max(b));
            }

            #[test]
            fn is_even_flips_with_one(n in 0u32..1_000_000) {
                prop_assert_ne!(is_even(n), is_even(n + 1));
            }
        }
    }
}
