from hypothesis import given
from hypothesis import strategies as st

from calc import clamp_add, is_even


@given(st.integers(0, 1000), st.integers(0, 1000), st.integers(0, 2000))
def test_clamp_add_never_exceeds_the_limit(a: int, b: int, limit: int) -> None:
    assert clamp_add(a, b, limit) <= limit


@given(st.integers(-1000, 1000))
def test_is_even_flips_with_one(n: int) -> None:
    assert is_even(n) != is_even(n + 1)
