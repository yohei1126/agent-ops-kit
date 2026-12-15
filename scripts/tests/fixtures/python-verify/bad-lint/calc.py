"""Add and parity helpers with an unused import."""

import math


def clamp_add(a: int, b: int, limit: int) -> int:
    """Return a + b, limited to at most limit."""
    return min(a + b, limit)


def is_even(n: int) -> bool:
    """Return True when n is even."""
    return n % 2 == 0
