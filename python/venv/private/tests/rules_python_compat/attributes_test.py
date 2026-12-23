"""Tests that a target using every `rules_python` attribute still runs."""

import unittest

from python.venv.private.tests.rules_python_compat import library


class AttributesTest(unittest.TestCase):
    """Test cases"""

    def test_library(self) -> None:
        """Test case"""
        self.assertEqual(library.MESSAGE, "La-Li-Lu-Le-Lo.")


if __name__ == "__main__":
    unittest.main()
