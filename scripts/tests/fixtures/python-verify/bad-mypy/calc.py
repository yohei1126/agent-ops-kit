"""Add and parity helpers with a static type error."""


def clamp_add(a: int, b: int, limit: int) -> int:
    """Return a + b, limited to at most limit."""
    return min(a + b, limit)


def is_even(n: int) -> bool:
    """Return True when n is even."""
    return n % 2 == 0


def wrong_type() -> int:
    """Return a value that does not match the annotated type."""
    return "not an integer"
