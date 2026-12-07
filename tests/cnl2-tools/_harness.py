"""Shared setup: make home/cnl2.py importable as `cnl2`.

Under the flake check CNL2_SRC points at the source file; manual runs from
the repo fall back to the sibling path.
"""
import os
import sys
import tempfile

sys.dont_write_bytecode = True


def _src():
    env = os.environ.get("CNL2_SRC")
    if env:
        return env
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    return os.path.join(root, "home", "cnl2.py")


_d = tempfile.mkdtemp(prefix="cnl2-pylib-")
os.symlink(_src(), os.path.join(_d, "cnl2.py"))
sys.path.insert(0, _d)
