"""Tests for how the process wrapper launches a program and cleans up its venv."""

import os
import platform
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from python.runfiles import Runfiles

_UNSET_VARS = (
    # Without `TEST_TMPDIR` the wrapper behaves as it does under `bazel run`.
    "TEST_TMPDIR",
    "RULES_VENV_EXTRACT_ROOT",
    "RULES_PYTHON_EXTRACT_ROOT",
    "RULES_VENV_PROCESS_WRAPPER_LEAK_VENV",
)

_IS_WINDOWS = platform.system() == "Windows"


def _wait_for_removal(path: Path, timeout: float = 30.0) -> bool:
    """Wait for `path` to be deleted. Cleanup can trail the program's exit."""
    deadline = time.monotonic() + timeout
    while path.exists():
        if time.monotonic() > deadline:
            return False
        time.sleep(0.05)

    return True


class CleanupTest(unittest.TestCase):
    """Tests for the temporary venv of a launched program."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(dir=os.environ.get("TEST_TMPDIR")))

    def _spawn_hold(self, env: dict[str, str]) -> tuple[subprocess.Popen[str], Path]:
        """Start the `hold` binary and return it with its `sys.executable`."""
        runfiles = Runfiles.Create()
        if not runfiles:
            raise OSError("Failed to locate runfiles.")

        # TODO: https://github.com/periareon/rules_venv/issues/37
        source_repo = None
        if _IS_WINDOWS:
            source_repo = ""

        binary = runfiles.Rlocation(os.environ["HOLD_RLOCATIONPATH"], source_repo)
        if not binary:
            raise FileNotFoundError(os.environ["HOLD_RLOCATIONPATH"])

        child_env = {
            key: value for key, value in os.environ.items() if key not in _UNSET_VARS
        }
        child_env.update({"TMPDIR": str(self.tmp), "TEMP": str(self.tmp)})
        child_env.update(env)

        proc = subprocess.Popen(  # pylint: disable=consider-using-with
            [binary],
            env=child_env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
        self.addCleanup(proc.kill)
        assert proc.stdout is not None

        interpreter = Path(proc.stdout.readline().strip())
        pid = int(proc.stdout.readline().strip())

        self.assertTrue(interpreter.is_relative_to(self.tmp), interpreter)
        self.assertTrue(interpreter.exists(), interpreter)

        # Where the process can be replaced, the program is the launched pid.
        if not _IS_WINDOWS:
            self.assertEqual(proc.pid, pid)

        return proc, interpreter

    def test_exit(self) -> None:
        """The venv is deleted once the program exits."""
        proc, interpreter = self._spawn_hold({})

        proc.communicate()

        self.assertEqual(0, proc.returncode)
        self.assertTrue(_wait_for_removal(interpreter), interpreter)
        self.assertEqual([], list(self.tmp.iterdir()))

    @unittest.skipIf(_IS_WINDOWS, "Windows runs the program as a subprocess.")
    def test_sigkill(self) -> None:
        """The venv is deleted even when the program cannot clean up."""
        proc, interpreter = self._spawn_hold({})

        # `signal.SIGKILL` does not exist on Windows, where this file is
        # still linted. `Popen.kill` sends it on Unix.
        proc.kill()
        proc.wait()

        self.assertLess(proc.returncode, 0)
        self.assertTrue(_wait_for_removal(interpreter), interpreter)
        self.assertEqual([], list(self.tmp.iterdir()))

    def test_leak_venv(self) -> None:
        """`RULES_VENV_PROCESS_WRAPPER_LEAK_VENV` leaves the venv in place."""
        proc, interpreter = self._spawn_hold(
            {"RULES_VENV_PROCESS_WRAPPER_LEAK_VENV": "1"}
        )

        proc.communicate()

        self.assertEqual(0, proc.returncode)
        self.assertFalse(_wait_for_removal(interpreter, timeout=1.0), interpreter)


if __name__ == "__main__":
    unittest.main()
