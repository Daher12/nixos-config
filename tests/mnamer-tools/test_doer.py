import errno
import io
import os
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

import _harness  # noqa: F401
import canned_tvmaze
import media_doer
import media_provider
from mnamer_ui import UI

FMT = "{series}/Season {season:02}/{series} - S{season:02}E{episode:02} - {title}.{extension}"


def _touch(path, data=b"abc"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as fh:
        fh.write(data)
    return path


class TestDoer(unittest.TestCase):
    def setUp(self):
        media_provider._EPISODE_CACHE.clear()
        canned_tvmaze.CALLS.clear()
        self.tmp = tempfile.TemporaryDirectory()
        self.src = os.path.join(self.tmp.name, "src")
        self.dest = os.path.join(self.tmp.name, "shows")
        os.makedirs(self.src)
        os.makedirs(self.dest)
        self.ui = UI(ascii_mode=True)

    def tearDown(self):
        self.tmp.cleanup()

    def _run(self, show_id, files, answers, replace_after=None):
        it = iter(answers)
        buf = io.StringIO()
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http), mock.patch(
            "builtins.input", lambda *_: next(it)
        ), redirect_stdout(buf):
            rc = media_doer.run_doer(
                show_id, files, self.dest, FMT, replace_after or {}, self.ui
            )
        return rc, buf.getvalue()

    def test_r1_accept_y(self):
        files = [_touch(os.path.join(self.src, f"Yakari {i:02d}.avi")) for i in range(1, 6)]
        rc, _out = self._run("74191", files, ["y", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E04 - Title 2x04.avi"))
        )

    def test_r2_custom_count_and_r11_missing_title(self):
        files = [_touch(os.path.join(self.src, f"Yakari {i:02d}.avi")) for i in range(1, 31)]
        rc, _out = self._run("74191", files, ["26", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )
        # Missing title on TVMaze for S01E02 drops " - "
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E02.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E04 - Title 2x04.avi"))
        )

    def test_r3_skip_season_n(self):
        files = [_touch(os.path.join(self.src, f"Yakari {i:02d}.avi")) for i in range(1, 3)]
        rc, _out = self._run("74191", files, ["n", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E01 - Title 2x01.avi"))
        )

    def test_r4_count_colon_start(self):
        files = [_touch(os.path.join(self.src, f"Yakari {i:02d}.avi")) for i in range(1, 14)]
        rc, out = self._run("74191", files, ["n", "9:5", "n", "n", "n", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E05 - Title 2x05.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E13 - Title 2x13.avi"))
        )
        self.assertIn("skipped: 4", out)

    def test_r5_preview_decline(self):
        files = [_touch(os.path.join(self.src, "Yakari 01.avi"))]
        rc, _out = self._run("74191", files, ["y", "n"])
        self.assertEqual(rc, 3)
        self.assertTrue(os.path.exists(files[0]))

    def test_r6_existing_target_refuses_all(self):
        files = [_touch(os.path.join(self.src, f"Yakari {i:02d}.avi")) for i in range(1, 3)]
        _touch(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        rc, out = self._run("74191", files, ["y", "y", "y"])
        self.assertEqual(rc, 1)
        self.assertIn("target already exists", out)
        self.assertTrue(all(os.path.exists(f) for f in files))

    def test_r7_sidecar_follows_and_r12_f3_summary(self):
        v = _touch(os.path.join(self.src, "Yakari 01.avi"))
        sc = _touch(os.path.join(self.src, "Yakari 01.srt"))
        rc, out = self._run("74191", [v], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(sc))
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.srt"))
        )
        self.assertIn("moved: 1 (+1 sidecar(s))", out)

    def test_r8_no_number_skipped(self):
        v1 = _touch(os.path.join(self.src, "Yakari 01.avi"))
        v2 = _touch(os.path.join(self.src, "Yakari Bonus.avi"))
        rc, out = self._run("74191", [v1, v2], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(v2))
        self.assertIn("skipped: 1", out)

    def test_r9_unknown_id(self):
        v1 = _touch(os.path.join(self.src, "Yakari 01.avi"))
        rc, out = self._run("999999", [v1], [])
        self.assertEqual(rc, 1)
        self.assertIn("TVMaze has no show 999999", out)

    def test_r10_exdev_copy_fallback(self):
        v1 = _touch(os.path.join(self.src, "Yakari 01.avi"), data=b"0123456789")

        def fail_exdev(_src, _dst):
            raise OSError(errno.EXDEV, "Invalid cross-device link")

        it = iter(["y", "y"])
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http), mock.patch(
            "builtins.input", lambda *_: next(it)
        ), mock.patch("os.replace", side_effect=fail_exdev), redirect_stdout(io.StringIO()):
            rc = media_doer.run_doer("74191", [v1], self.dest, FMT, {}, self.ui)
        self.assertEqual(rc, 0)
        dst = os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi")
        self.assertFalse(os.path.exists(v1))
        self.assertEqual(os.path.getsize(dst), 10)

    def test_r13_sxxexx_preassigned(self):
        v = _touch(os.path.join(self.src, "Yakari.S02E03.mkv"))
        rc, out = self._run("74191", [v], ["y"])
        self.assertEqual(rc, 0)
        self.assertIn("from the file name", out)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E03 - Title 2x03.mkv"))
        )

    def test_r14_mixed(self):
        v1 = _touch(os.path.join(self.src, "Yakari 01.avi"))
        v2 = _touch(os.path.join(self.src, "Yakari.S02E03.mkv"))
        rc, _out = self._run("74191", [v1, v2], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E03 - Title 2x03.mkv"))
        )

    def test_r15_x_form(self):
        v = _touch(os.path.join(self.src, "Yakari.2x03.mkv"))
        rc, _out = self._run("74191", [v], ["y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E03 - Title 2x03.mkv"))
        )
