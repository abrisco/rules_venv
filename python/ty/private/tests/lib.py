"""A typed library."""

from collections.abc import Sequence


def add(a: int, b: int) -> int:
    """Add two integers."""
    return a + b


def total(values: Sequence[int]) -> int:
    """Add a sequence of integers.

    The annotation and the exception keep ty resolving `typing` and
    `builtins` from typeshed instead of the interpreter's own sources.
    """
    if not values:
        raise ValueError("Cannot total an empty sequence")
    return sum(values)
