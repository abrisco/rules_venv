"""Report this process, then stay alive until stdin is closed."""

import os
import sys


def main() -> None:
    """The main entrypoint."""
    print(sys.executable)
    print(os.getpid(), flush=True)
    sys.stdin.read()


if __name__ == "__main__":
    main()
