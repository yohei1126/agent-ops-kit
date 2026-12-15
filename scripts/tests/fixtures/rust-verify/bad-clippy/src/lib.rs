//! Fixture that fails clippy with warnings denied.

/// Returns the flag.
pub fn flag(x: bool) -> bool {
    if x == true {
        return true;
    }
    false
}
