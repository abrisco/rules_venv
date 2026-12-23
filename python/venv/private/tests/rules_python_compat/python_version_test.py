"""Tests that a target can choose the Python version it runs with."""

import sys
import unittest

EXPECTED = sys.argv.pop(1)


class PythonVersionTest(unittest.TestCase):
    """Test cases"""

    def test_version(self) -> None:
        """The interpreter is the version the target asked for."""
        self.assertEqual(f"{sys.version_info.major}.{sys.version_info.minor}", EXPECTED)


if __name__ == "__main__":
    unittest.main()
