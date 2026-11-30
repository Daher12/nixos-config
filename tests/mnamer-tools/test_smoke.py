import unittest

import _harness  # noqa: F401  (puts the tool modules on sys.path)
import media_doer  # noqa: E402
import media_provider  # noqa: E402
import mnamer_tools  # noqa: E402
import mnamer_ui  # noqa: E402


class Smoke(unittest.TestCase):
    def test_modules_import(self):
        self.assertTrue(callable(media_provider.search_show))
        self.assertTrue(callable(media_doer.run_doer))
        self.assertTrue(hasattr(mnamer_ui, "Box"))
