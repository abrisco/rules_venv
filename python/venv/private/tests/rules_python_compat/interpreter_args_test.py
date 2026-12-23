"""Tests that `interpreter_args` reach the interpreter."""

import sys
import unittest


class InterpreterArgsTest(unittest.TestCase):
    """Test cases"""

    def test_optimize(self) -> None:
        """The target passes `-O`."""
        self.assertEqual(sys.flags.optimize, 1)


if __name__ == "__main__":
    unittest.main()
