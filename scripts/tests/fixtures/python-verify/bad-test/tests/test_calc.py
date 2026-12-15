from calc import clamp_add, is_even


def test_clamp_add_adds_below_the_limit() -> None:
    assert clamp_add(1, 2, 10) == 4


def test_clamp_add_stops_at_the_limit() -> None:
    assert clamp_add(5, 6, 8) == 8
    assert clamp_add(1, 2, 3) == 3
    assert clamp_add(1, 2, 2) == 2


def test_is_even_matches_parity() -> None:
    assert is_even(0)
    assert is_even(2)
    assert is_even(4)
    assert not is_even(1)
    assert not is_even(3)
