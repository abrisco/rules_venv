"""A typed test."""

import unittest

from python.ty.private.tests.lib import add, total


class AddTest(unittest.TestCase):
    """Tests for add."""

    def test_add(self) -> None:
        """Verify add returns the sum."""
        self.assertEqual(add(1, 2), 3)

    def test_total(self) -> None:
        """Verify total returns the sum."""
        self.assertEqual(total([1, 2, 3]), 6)


if __name__ == "__main__":
    unittest.main()
