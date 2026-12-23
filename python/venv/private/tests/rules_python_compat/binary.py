"""A binary whose target sets attributes that only `rules_python` acts on."""

from python.venv.private.tests.rules_python_compat import library

if __name__ == "__main__":
    print(library.MESSAGE)
