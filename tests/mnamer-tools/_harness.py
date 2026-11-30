"""Shared setup: put the underscore-named tool modules on sys.path.

Under the flake check MNAMER_PYLIB is the built pkgs.mnamer-python-lib;
manual runs from the repo fall back to a temp dir of symlinks.
"""
import os
import sys
import tempfile

sys.dont_write_bytecode = True


def _lib():
    d = os.environ.get("MNAMER_PYLIB")
    if d:
        return d
    d = tempfile.mkdtemp(prefix="mnamer-pylib-")
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    src = os.path.join(root, "modules", "features")
    for name in ("mnamer_ui", "media_provider", "media_doer", "mnamer_tools"):
        os.symlink(
            os.path.join(src, name.replace("_", "-") + ".py"),
            os.path.join(d, name + ".py"),
        )
    return d


sys.path.insert(0, _lib())
