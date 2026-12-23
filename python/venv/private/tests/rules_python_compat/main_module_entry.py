"""An entrypoint that is only ever named by `main_module`."""

import sys
import unittest


class MainModuleTest(unittest.TestCase):
    """Test cases"""

    def test_run_as_main(self) -> None:
        """The module is run as `__main__`, as `python -m` would."""
        self.assertEqual(__name__, "__main__")

    def test_argv(self) -> None:
        """`sys.argv[0]` is this module and not what launched it."""
        self.assertTrue(sys.argv[0].endswith("main_module_entry.py"), sys.argv[0])


if __name__ == "__main__":
    unittest.main()
