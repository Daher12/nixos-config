import errno
import io
import os
import signal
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
        # "26" is a typed count: the season is asked about again (one "n").
        rc, _out = self._run("74191", files, ["26", "n", "y", "y"])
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
        rc, out = self._run("74191", files, ["n", "9:5", "n", "n", "n", "n", "y"])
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

    def test_r6_existing_target_skips_only_that_group(self):
        files = [_touch(os.path.join(self.src, f"Yakari {i:02d}.avi")) for i in range(1, 3)]
        _touch(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        rc, out = self._run("74191", files, ["y", "y", "y"])
        # A blocked row is skipped, not a failure: only a real one gives rc 1.
        self.assertEqual(rc, 0)
        self.assertIn("target exists", out)
        self.assertIn("skipped: 1", out)
        self.assertTrue(os.path.exists(files[0]))
        self.assertTrue(
            os.path.exists(os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E01 - Title 2x01.avi"))
        )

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
        calls = {"n": 0}

        def fail_first_exdev(src, dst):
            calls["n"] += 1
            if calls["n"] == 1:
                raise OSError(errno.EXDEV, "Invalid cross-device link")
            os.rename(src, dst)

        it = iter(["y", "y"])
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http), mock.patch(
            "builtins.input", lambda *_: next(it)
        ), mock.patch("os.replace", side_effect=fail_first_exdev), redirect_stdout(io.StringIO()):
            rc = media_doer.run_doer("74191", [v1], self.dest, FMT, {}, self.ui)
        self.assertEqual(rc, 0)
        dst = os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi")
        self.assertFalse(os.path.exists(v1))
        self.assertEqual(os.path.getsize(dst), 10)

    def test_r30_failed_exdev_copy_keeps_source_and_no_part_file(self):
        v1 = _touch(os.path.join(self.src, "Yakari 01.avi"), data=b"0123456789")
        dst = os.path.join(self.dest, "out.avi")

        def fail_exdev(_src, _dst):
            raise OSError(errno.EXDEV, "Invalid cross-device link")

        with mock.patch("os.replace", side_effect=fail_exdev), mock.patch(
            "shutil.copyfileobj", side_effect=OSError("copy failed")
        ):
            with self.assertRaises(OSError):
                media_doer.move_file(v1, dst)
        self.assertTrue(os.path.exists(v1))
        self.assertFalse(os.path.exists(dst))
        self.assertEqual([n for n in os.listdir(self.dest) if n.endswith(".part")], [])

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
        # The repeated 05 ends the default chunk (a second file with the same
        # number is never placed silently), so season 2 is typed as 2.
        rc, out = self._run("74191", files, ["y", "2", "y"])
        self.assertIn("(no. 5)", out)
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
            "Show.German.AAC.2.0.mkv": "no number",
            "Show.German.AAC2.0.x264.mkv": "no number",
            "Show.German.DD+2.0.mkv": "no number",
            "Show.German.EAC3.5.1.mkv": "no number",
        }
        for name, expected in cases.items():
            num, reason = media_doer.parse_own_number(os.path.join(self.src, name))
            self.assertIsNone(num, name)
            self.assertIn(expected, reason, name)
        num, _reason = media_doer.parse_own_number(
            os.path.join(self.src, "Show.05.German.1080p.x264.mkv")
        )
        self.assertEqual(num, 5)
        # An episode number before the first tag wins over numbers inside
        # the tags (AAC.2.0 must not become the episode).
        num, _reason = media_doer.parse_own_number(
            os.path.join(self.src, "Show.05.German.AAC.2.0.mkv")
        )
        self.assertEqual(num, 5)
        # A language word that is part of the title must not eat the number.
        num, _reason = media_doer.parse_own_number(
            os.path.join(self.src, "The.English.05.mkv")
        )
        self.assertEqual(num, 5)

    def test_r27_multi_episode_pattern(self):
        for name in (
            "Show.S01E01E02.mkv",
            "Show.S01E01-E02.mkv",
            "Show.S01E01-02.mkv",
            "Show.S01E01-S01E02.mkv",
            "Show.S01E01.E02.mkv",
            "Show.1x01-02.mkv",
            "Show.1x01-1x02.mkv",
            "Show.1x01x02.mkv",
        ):
            self.assertTrue(media_doer.is_multi_episode(os.path.join(self.src, name)), name)
        for name in (
            "Show.S01E01.33.mkv",
            "Show.S01E04.7.Days.mkv",
            "Show.S01E01.mkv",
            "Show.1x01.mkv",
            "Show.720x576.mkv",
        ):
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
        self.assertEqual(media_doer.existing_series_dir(self.dest, "Ärger"), "Ärger")
        self.assertEqual(media_doer.existing_series_dir(self.dest, "Örger"), "Örger")
        self.assertEqual(media_doer.existing_series_dir(self.dest, "Shōgun"), "Shōgun")
        self.assertEqual(media_doer.existing_series_dir(self.dest, "Shgun"), "Shgun")

    def test_r31_execute_moves_blocks_existing_episode(self):
        src = _touch(os.path.join(self.src, "Yakari 01.avi"))
        season = os.path.join(self.dest, "Yakari", "Season 01")
        _touch(os.path.join(season, "Yakari - S01E01 - Other Title.avi"))
        dst = os.path.join(season, "Yakari - S01E01 - Title 1x01.avi")
        out = io.StringIO()
        with redirect_stdout(out):
            moved, _sc, failed = media_doer.execute_moves([[(src, dst)]], self.ui)
        self.assertEqual((moved, failed), (0, 1))
        self.assertIn("already in library", out.getvalue())
        self.assertTrue(os.path.exists(src))
        self.assertFalse(os.path.exists(dst))

    def test_r32_execute_moves_ignores_subtitle_for_episode_check(self):
        src = _touch(os.path.join(self.src, "Yakari 01.avi"))
        season = os.path.join(self.dest, "Yakari", "Season 01")
        _touch(os.path.join(season, "Yakari - S01E01 - Title 1x01.de.srt"))
        dst = os.path.join(season, "Yakari - S01E01 - Title 1x01.avi")
        with redirect_stdout(io.StringIO()):
            moved, _sc, failed = media_doer.execute_moves([[(src, dst)]], self.ui)
        self.assertEqual((moved, failed), (1, 0))
        self.assertTrue(os.path.exists(dst))

    def test_r33_interrupt_deferred_to_group_boundary(self):
        video = _touch(os.path.join(self.src, "Yakari 01.avi"))
        sidecar = _touch(os.path.join(self.src, "Yakari 01.srt"))
        later = _touch(os.path.join(self.src, "Yakari 02.avi"))
        dst_video = os.path.join(self.dest, "one.avi")
        dst_sidecar = os.path.join(self.dest, "one.srt")
        dst_later = os.path.join(self.dest, "two.avi")
        groups = [
            [(video, dst_video), (sidecar, dst_sidecar)],
            [(later, dst_later)],
        ]
        real_move = media_doer.move_file

        def interrupting_move(src, dst):
            real_move(src, dst)
            if src == video:
                signal.raise_signal(signal.SIGINT)

        with mock.patch(
            "media_doer.move_file", side_effect=interrupting_move
        ), redirect_stdout(io.StringIO()):
            with self.assertRaises(KeyboardInterrupt):
                media_doer.execute_moves(groups, self.ui)
        # The interrupted group finished (sidecar included); the next one
        # never started.
        self.assertTrue(os.path.exists(dst_video))
        self.assertTrue(os.path.exists(dst_sidecar))
        self.assertTrue(os.path.exists(later))
        self.assertFalse(os.path.exists(dst_later))

    def test_r34_broken_stdout_does_not_abort_group(self):
        video = _touch(os.path.join(self.src, "Yakari 01.avi"))
        sidecar = _touch(os.path.join(self.src, "Yakari 01.srt"))
        dst_video = os.path.join(self.dest, "one.avi")
        dst_sidecar = os.path.join(self.dest, "one.srt")
        real_print = print
        calls = {"n": 0}

        def flaky_print(*args, **kwargs):
            calls["n"] += 1
            if calls["n"] == 1:
                raise OSError("broken pipe")
            return real_print(*args, **kwargs)

        with mock.patch(
            "builtins.print", side_effect=flaky_print
        ), redirect_stdout(io.StringIO()):
            moved, sidecars, failed = media_doer.execute_moves(
                [[(video, dst_video), (sidecar, dst_sidecar)]], self.ui
            )
        self.assertEqual((moved, sidecars, failed), (1, 1, 0))
        self.assertTrue(os.path.exists(dst_video))
        self.assertTrue(os.path.exists(dst_sidecar))

    def test_r35_subtitle_destination_not_blocked_by_existing_video(self):
        src = _touch(os.path.join(self.src, "Yakari 01.de.srt"))
        season = os.path.join(self.dest, "Yakari", "Season 01")
        _touch(os.path.join(season, "Yakari - S01E01 - Title 1x01.mkv"))
        dst = os.path.join(season, "Yakari - S01E01 - Title 1x01.de.srt")
        with redirect_stdout(io.StringIO()):
            moved, _sc, failed = media_doer.execute_moves([[(src, dst)]], self.ui)
        self.assertEqual((moved, failed), (1, 0))
        self.assertTrue(os.path.exists(dst))

    def test_r36_plan_keeps_sxxexx_visible_on_narrow_terminal(self):
        name = "Die.3.Fragezeichen.und.die.geheime.Hoehle.05.German.WEBDL.1080p.x264.mkv"
        v = _touch(os.path.join(self.src, name))
        long_title = [{"season": 1, "number": 1, "name": "A rather long episode title " + "x" * 20}]
        with mock.patch.object(canned_tvmaze, "EPISODES", long_title), mock.patch.object(
            UI, "width", return_value=80
        ):
            _rc, out = self._run("74191", [v], ["y", "n"])
        self.assertIn("S01E01", out)
        self.assertIn(name, out)

    def test_r37_series_folder_with_dot_is_sanitized(self):
        dst = media_doer.format_destination(
            self.dest, FMT, "Mr. Bean: The Animated Series", 1, 2, "Missing Teddy", ".mkv", {}
        )
        self.assertEqual(
            os.path.relpath(dst, self.dest),
            "Mr. Bean The Animated Series/Season 01/"
            "Mr. Bean The Animated Series - S01E02 - Missing Teddy.mkv",
        )

    def test_r38_kinder_lane_behind_symlink_targets_kinder_library(self):
        real_lane = os.path.join(self.tmp.name, "real-kinder")
        os.makedirs(real_lane)
        link = os.path.join(self.tmp.name, "link-kinder")
        os.symlink(real_lane, link)
        v = _touch(os.path.join(real_lane, "Yakari 01.avi"))
        kinder_shows = os.path.join(self.tmp.name, "kinder-shows")
        main_shows = os.path.join(self.tmp.name, "main-shows")
        env = {
            "DOER_SHOWS_DIR": main_shows,
            "DOER_KINDER_SHOWS_DIR": kinder_shows,
            "DOER_KINDER_LANE": link,
            "DOER_EPISODE_FORMAT": FMT,
            "DOER_REPLACE_AFTER": "{}",
            "DOER_IGNORE": "[]",
        }
        it = iter(["y", "y"])
        with mock.patch.dict(os.environ, env), mock.patch(
            "builtins.input", lambda *_: next(it)
        ), mock.patch("media_provider._http_json", canned_tvmaze.fake_http), redirect_stdout(
            io.StringIO()
        ):
            rc = media_doer.main(["74191", real_lane])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(
                os.path.join(kinder_shows, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi")
            )
        )
        self.assertFalse(os.path.exists(os.path.join(main_shows, "Yakari")))
        self.assertFalse(os.path.exists(v))

    def _run_recording(self, show_id, files, answers, replace_after=None):
        """Like _run, plus the prompt texts — input() never prints them."""
        it = iter(answers)
        prompts = []
        buf = io.StringIO()

        def ask(prompt=""):
            prompts.append(prompt)
            return next(it)

        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http), mock.patch(
            "builtins.input", ask
        ), redirect_stdout(buf):
            rc = media_doer.run_doer(
                show_id, files, self.dest, FMT, replace_after or {}, self.ui
            )
        return rc, buf.getvalue(), prompts

    def _two_season_folders(self):
        """S1/ and S2/ with Yakari 01 + 02 each, passed in interleaved order."""
        return [
            _touch(os.path.join(self.src, folder, f"Yakari {n:02d}.avi"))
            for folder, n in (("S2", 2), ("S1", 2), ("S2", 1), ("S1", 1))
        ]

    def test_r39_folders_in_turn_and_default_ends_at_restart(self):
        eps = [
            {"season": s, "number": n, "name": f"Title {s}x{n:02d}"}
            for s in (1, 2)
            for n in (1, 2, 3)
        ]
        with mock.patch.object(canned_tvmaze, "EPISODES", eps):
            rc, out, prompts = self._run_recording(
                "74191", self._two_season_folders(), ["y", "y", "y"]
            )
        self.assertEqual(rc, 0)
        for season, folder in ((1, "S1"), (2, "S2")):
            for n in (1, 2):
                self.assertFalse(
                    os.path.exists(os.path.join(self.src, folder, f"Yakari {n:02d}.avi"))
                )
                self.assertTrue(
                    os.path.exists(
                        os.path.join(
                            self.dest,
                            "Yakari",
                            f"Season 0{season}",
                            f"Yakari - S0{season}E0{n} - Title {season}x0{n}.avi",
                        )
                    )
                )
        # Each default covers one folder only (long or short prompt form).
        self.assertRegex("".join(prompts), r"Season 1 \(2 files\)|the next 2 files to season 1")
        self.assertRegex("".join(prompts), r"Season 2 \(2 files\)|the next 2 files to season 2")
        self.assertIn('restart at "S2/Yakari 01.avi" (no. 1)', out)

    def test_r40_typed_count_may_cross_a_restart(self):
        rc, _out = self._run("74191", self._two_season_folders(), ["4", "y"])
        self.assertEqual(rc, 0)
        names = sorted(os.listdir(os.path.join(self.dest, "Yakari", "Season 01")))
        self.assertEqual([n[:15] for n in names], [f"Yakari - S01E0{n}" for n in (1, 2, 3, 4)])

    def test_r41_own_numbers_pick_the_episode_slot(self):
        def numbered(*names):
            paths = [os.path.join(self.src, n) for n in names]
            nums = media_doer.own_numbers(paths)
            return [nums[p] for p in paths]

        self.assertEqual(
            numbered("Die.3.Fragezeichen.05.mkv", "Die.3.Fragezeichen.06.mkv"),
            [(5, None), (6, None)],
        )
        # Alone it still reads as 05 (last slot) — the rule the picker groups by.
        self.assertEqual(numbered("Die.3.Fragezeichen.05.mkv"), [(5, None)])
        # Dates and bare season/episode markers stay gated out before the picker.
        self.assertEqual(numbered("Show.S01.mkv"), [(None, "no number — skipped")])
        self.assertEqual(numbered("Show.E05.mkv"), [(None, "no number — skipped")])
        self.assertEqual(
            numbered("heute.show.10.12.2026.mkv"), [(None, "date-like name — skipped")]
        )
        # Two slots that both vary cannot be told apart.
        self.assertEqual(
            [r for _n, r in numbered("Show.3.05.mkv", "Show.4.06.mkv")],
            ["ambiguous numbering in the file name"] * 2,
        )
        files = [_touch(os.path.join(self.src, n)) for n in ("Show.3.05.mkv", "Show.4.06.mkv")]
        rc, out = self._run("74191", files, [])
        self.assertEqual(rc, 0)
        self.assertIn("ambiguous", out)
        self.assertTrue(all(os.path.exists(f) for f in files))

    def test_r42_season_prompt_shows_the_picked_number(self):
        v = _touch(os.path.join(self.src, "Die.3.Fragezeichen.05.mkv"))
        rc, out = self._run("74191", [v], ["y", "n"])
        self.assertEqual(rc, 3)
        self.assertIn("(no. 5)", out)
        self.assertNotIn("not consecutive", out)

    def test_r43_k_keeps_file_numbers_across_a_gap(self):
        files = [
            _touch(os.path.join(self.src, f"Yakari {n:02d}.avi"))
            for n in (1, 2, 3, 4, 5, 10, 11, 12, 13)
        ]
        rc, _out = self._run("74191", files, ["k", "y"])
        self.assertEqual(rc, 0)
        names = sorted(os.listdir(os.path.join(self.dest, "Yakari", "Season 01")))
        self.assertEqual(len(names), 9)
        for n in (5, 10, 13):
            self.assertIn(f"Yakari - S01E{n:02d}", " ".join(names))
        self.assertNotIn("Yakari - S01E06", " ".join(names))

    def test_r44_typed_count_stays_on_the_season(self):
        files = [_touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in range(1, 10)]
        rc, _out = self._run("74191", files, ["5", "4:10", "y"])
        self.assertEqual(rc, 0)
        names = sorted(os.listdir(os.path.join(self.dest, "Yakari", "Season 01")))
        self.assertEqual(
            [n[9:15] for n in names],
            ["S01E01", "S01E02", "S01E03", "S01E04", "S01E05", "S01E10", "S01E11", "S01E12", "S01E13"],
        )

    def test_r45_season_jump_forward_only(self):
        files = [_touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in (1, 2, 3)]
        # No season 9, and season 1 lies behind: both re-ask, nothing moves.
        rc, out = self._run("74191", files, ["s9", "n", "n", "n", "n", "n"])
        self.assertEqual(rc, 0)
        self.assertIn("invalid answer", out)
        rc, out = self._run("74191", files, ["s2", "s1", "n", "n", "n", "n"])
        self.assertEqual(rc, 0)
        self.assertIn("jumps go forward only", out)
        self.assertTrue(all(os.path.exists(f) for f in files))
        rc, _out = self._run("74191", files, ["s3", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(
                os.path.join(self.dest, "Yakari/Season 03/Yakari - S03E01 - Title 3x01.avi")
            )
        )

    def test_r46_mixed_sxxexx_series_warns(self):
        files = [_touch(os.path.join(self.src, n)) for n in ("A.S01E01.mkv", "B.S01E02.mkv")]
        rc, out = self._run("74191", files, ["y"])
        self.assertEqual(rc, 0)
        self.assertIn("more than one series: " + '"A", "B"', out)

    def test_r47_r_redoes_the_season_answers(self):
        files = [_touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in (1, 2)]
        rc, _out = self._run("74191", files, ["n", "y", "r", "y", "n", "n", "n", "n", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(
                os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi")
            )
        )
        self.assertTrue(os.path.exists(files[1]))
        # EOF at the plan prompt still declines — r never loops on a closed stdin.
        answers = iter(["n", "y"])

        def ask_or_eof(prompt=""):
            try:
                return next(answers)
            except StopIteration:
                raise EOFError

        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http), mock.patch(
            "builtins.input", ask_or_eof
        ), redirect_stdout(io.StringIO()):
            rc = media_doer.run_doer("74191", files, self.dest, FMT, {}, self.ui)
        self.assertEqual(rc, 3)

    def test_r48_plan_marks_library_conflicts_before_the_prompt(self):
        files = [_touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in (1, 2)]
        _touch(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Other cut.mkv"))
        rc, out = self._run("74191", files, ["y", "y", "n"])
        self.assertEqual(rc, 3)
        self.assertIn("already in library", out)
        self.assertIn("1 of these cannot be placed", out)
        self.assertTrue(all(os.path.exists(f) for f in files))

    def test_r49_plan_marks_batch_twins(self):
        files = [_touch(os.path.join(self.src, n)) for n in ("A.S01E01.mkv", "A.S01E01.avi")]
        rc, out = self._run("74191", files, ["n"])
        self.assertEqual(rc, 3)
        self.assertIn("duplicate S01E01 in this batch", out)

    def test_r50_k_warns_when_numbers_run_past_the_season(self):
        files = [_touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in range(1, 14)]
        rc, out = self._run("74191", files, ["k", "n"])
        self.assertEqual(rc, 3)
        self.assertIn("12 file number(s) run past season 1's 1 episodes", out)
        self.assertTrue(all(os.path.exists(f) for f in files))

    def test_r51_own_numbers_share_the_gate_pattern(self):
        def numbered(*names):
            paths = [os.path.join(self.src, n) for n in names]
            nums = media_doer.own_numbers(paths)
            return [nums[p] for p in paths]

        # "_" is a separator for the gate, so the slot picker sees it too.
        self.assertEqual(
            numbered("Feuerwehrmann_Sam_05.mkv", "Feuerwehrmann_Sam_06.mkv"),
            [(5, None), (6, None)],
        )
        self.assertEqual(numbered("Show_05.mkv"), [(5, None)])
        self.assertEqual(
            numbered("Show_05_Part_2.mkv", "Show_06_Part_2.mkv"), [(5, None), (6, None)]
        )
        # A bare "S01." season marker is not an episode slot.
        self.assertEqual(numbered("Show.S01.05.mkv", "Show.S02.06.mkv"), [(5, None), (6, None)])
        # Numbers that share one separator are still two slots.
        self.assertEqual(numbered("Show.2.05.mkv", "Show.2.06.mkv"), [(5, None), (6, None)])
        # The underscore path hits the same slot picker.
        self.assertEqual([n for n, _r in numbered("Show_3_05.mkv", "Show_4_06.mkv")], [None, None])
        self.assertEqual(numbered("Show_2_05.mkv", "Show_2_06.mkv"), [(5, None), (6, None)])

    def test_r52_plan_marks_a_taken_sidecar_destination(self):
        video = _touch(os.path.join(self.src, "Yakari 01.avi"))
        sidecar = _touch(os.path.join(self.src, "Yakari 01.de.srt"))
        _touch(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.de.srt"))
        rc, out = self._run("74191", [video], ["y", "n"])
        self.assertEqual(rc, 3)
        self.assertIn("target exists", out)
        self.assertTrue(os.path.exists(video) and os.path.exists(sidecar))

    def test_r53_blocked_rows_are_skipped_not_failed(self):
        files = [_touch(os.path.join(self.src, f"Yakari {n:02d}.avi")) for n in (1, 2)]
        _touch(os.path.join(self.dest, "Yakari/Season 01/Yakari - S01E01 - Other cut.avi"))
        rc, out = self._run("74191", files, ["y", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(files[0]))
        self.assertTrue(
            os.path.exists(
                os.path.join(self.dest, "Yakari/Season 02/Yakari - S02E01 - Title 2x01.avi")
            )
        )
        self.assertIn("skipped: 1 (Yakari 01.avi (not moved", out)
