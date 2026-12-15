//! Fixture with one documented unsafe block and no proptest dependency.

/// Reads the first byte of a non-empty slice.
pub fn first(bytes: &[u8]) -> Option<u8> {
    if bytes.is_empty() {
        return None;
    }
    // SAFETY: the slice is not empty, so index 0 is in bounds.
    Some(unsafe { *bytes.get_unchecked(0) })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_reads_the_first_byte() {
        assert_eq!(first(&[7, 8]), Some(7));
        assert_eq!(first(&[]), None);
    }
}
