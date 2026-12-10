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

    def test_r16_titles_ending_in_s_or_e(self):
        files = [
            _touch(os.path.join(self.src, "Friends.05.avi")),
            _touch(os.path.join(self.src, "Die.Sendung.mit.der.Maus.05.avi")),
            _touch(os.path.join(self.src, "Meine.Freunde.03.avi")),
        ]
        rc, out = self._run("74191", files, ["y", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertIn("skipped: 0", out)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E01 - Title 2x01.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E02 - Title 2x02.avi"))
        )

    def test_r17_slash_in_series_becomes_dash(self):
        v = _touch(os.path.join(self.src, "Yakari 01.avi"))
        with mock.patch.dict(canned_tvmaze.YAKARI, {"name": "Fate/Zero"}):
            rc, _out = self._run("74191", [v], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(
                os.path.join(
                    self.dest,
                    "Fate-Zero/Season 01/Fate-Zero - S01E01 - Title 1x01.avi",
                )
            )
        )

    def test_r18_language_suffixed_sidecars_follow(self):
        v = _touch(os.path.join(self.src, "Yakari 01.avi"))
        de = _touch(os.path.join(self.src, "Yakari 01.de.srt"))
        forced = _touch(os.path.join(self.src, "Yakari 01.en.forced.srt"))
        rc, out = self._run("74191", [v], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(de))
        self.assertFalse(os.path.exists(forced))
        base = os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01")
        self.assertTrue(os.path.exists(base + ".de.srt"))
        self.assertTrue(os.path.exists(base + ".en.forced.srt"))
        self.assertIn("(+2 sidecar(s))", out)

    def test_r19_resolution_is_not_an_episode(self):
        v = _touch(os.path.join(self.src, "Yakari 720x576.avi"))
        rc, out = self._run("74191", [v], [])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(v))
        self.assertIn("skipped: 1", out)
        self.assertIn("no number", out)

    def test_r20_multi_episode_files_skipped(self):
        files = [
            _touch(os.path.join(self.src, "Yakari.S01E01-E02.mkv")),
            _touch(os.path.join(self.src, "Yakari.S01E01E02.mkv")),
        ]
        rc, out = self._run("74191", files, [])
        self.assertEqual(rc, 0)
        self.assertIn("multi-episode", out)
        self.assertIn("skipped: 2", out)
        self.assertTrue(all(os.path.exists(f) for f in files))

    def test_r21_year_tagged_episode_and_full_date(self):
        tagged = _touch(os.path.join(self.src, "Yakari.2024.05.avi"))
        dated = _touch(os.path.join(self.src, "Yakari.2024.05.12.avi"))
        rc, out = self._run("74191", [tagged, dated], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertFalse(os.path.exists(tagged))
        self.assertTrue(os.path.exists(dated))
        self.assertIn("date-like name", out)
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )

    def test_r22_gap_warning(self):
        files = [
            _touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in (1, 2, 4)
        ]
        rc, out = self._run("74191", files, ["y", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertIn("not consecutive (1, 2, 4)", out)

    def test_r23_ignore_patterns_filter_extras(self):
        video = _touch(os.path.join(self.src, "Yakari 01.avi"))
        trailer = _touch(os.path.join(self.src, "Yakari 01.trailer.mkv"))
        videos = media_doer.collect_videos(
            self.src, [r"(?:^|[/._ -])trailer\.[^./]+$"]
        )
        self.assertEqual(videos, [video])
        self.assertNotIn(trailer, videos)

    def test_r24_existing_show_folder_reused(self):
        _touch(os.path.join(self.dest, "Spongebob Squarepants", ".keep"))
        v = _touch(os.path.join(self.src, "Yakari 01.avi"))
        with mock.patch.dict(canned_tvmaze.YAKARI, {"name": "SpongeBob SquarePants"}):
            rc, _out = self._run("74191", [v], ["y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(
                os.path.join(
                    self.dest,
                    "Spongebob Squarepants/Season 01/SpongeBob SquarePants - S01E01 - Title 1x01.avi",
                )
            )
        )

    def test_r25_sanitizer_matches_mnamer(self):
        dst = media_doer.format_destination(
            self.dest,
            FMT,
            "Law & Order: SVU",
            1,
            1,
            "Pilot",
            ".mkv",
            {"@": "at"},
        )
        self.assertTrue(
            dst.endswith("Law  Order SVU/Season 01/Law  Order SVU - S01E01 - Pilot.mkv")
        )

    def test_r26_release_tags_do_not_become_episode_numbers(self):
        cases = {
            "heute.show.10.12.2026.mkv": "date",
            "Movie.DTS.5.1.mkv": "no number",
            "Movie.H.264.mkv": "no number",
            "Movie.1080p.WEB.x264.mkv": "no number",
        }
        for name, expected in cases.items():
            num, reason = media_doer.parse_own_number(os.path.join(self.src, name))
            self.assertIsNone(num, name)
            self.assertIn(expected, reason, name)
        num, _reason = media_doer.parse_own_number(
            os.path.join(self.src, "Show.05.German.1080p.x264.mkv")
        )
        self.assertEqual(num, 5)

    def test_r27_multi_episode_pattern(self):
        for name in (
            "Show.S01E01E02.mkv",
            "Show.S01E01-E02.mkv",
            "Show.S01E01-02.mkv",
            "Show.S01E01.E02.mkv",
        ):
            self.assertTrue(media_doer.is_multi_episode(os.path.join(self.src, name)), name)
        for name in ("Show.S01E01.33.mkv", "Show.S01E04.7.Days.mkv", "Show.S01E01.mkv"):
            self.assertFalse(media_doer.is_multi_episode(os.path.join(self.src, name)), name)

    def test_r28_sidecar_suffixes_restricted(self):
        v = _touch(os.path.join(self.src, "Movie.mkv"))
        good = [
            _touch(os.path.join(self.src, n))
            for n in ("Movie.de.srt", "Movie.en.forced.srt", "Movie.sdh.srt", "Movie.srt")
        ]
        _touch(os.path.join(self.src, "Movie.Extended.srt"))
        self.assertEqual(media_doer.find_sidecars(v), good)

    def test_r29_series_folder_fold_keeps_unicode(self):
        for name in ("Ärger", "Örger", "Shōgun", "Shgun"):
            os.makedirs(os.path.join(self.dest, name))
        self.assertEqual(media_doer._existing_series_dir(self.dest, "Ärger"), "Ärger")
        self.assertEqual(media_doer._existing_series_dir(self.dest, "Örger"), "Örger")
        self.assertEqual(media_doer._existing_series_dir(self.dest, "Shōgun"), "Shōgun")
        self.assertEqual(media_doer._existing_series_dir(self.dest, "Shgun"), "Shgun")
