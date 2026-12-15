"""Fixture helpers that every verification stage accepts."""


def clamp_add(a: int, b: int, limit: int) -> int:
    """Add two numbers and stop at the limit."""
    return min(a + b, limit)


def is_even(n: int) -> bool:
    """Tell whether a number is even."""
    return n % 2 == 0
