//! Fixture whose test fails.

/// Adds one.
pub fn inc(n: u32) -> u32 {
    n + 1
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inc_adds_one() {
        assert_eq!(inc(1), 3);
    }
}
