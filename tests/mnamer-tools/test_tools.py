import io
import json
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import _harness  # noqa: F401
import canned_tvmaze
import fake_mnamer
import media_doer
import media_provider
import mnamer_tools
from mnamer_ui import UI

FMT = "{series}/Season {season:02}/{series} - S{season:02}E{episode:02} - {title}.{extension}"


def _touch(path, data=b"payload"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as fh:
        fh.write(data)
    return path


class TestTools(unittest.TestCase):
    def setUp(self):
        media_provider._EPISODE_CACHE.clear()
        canned_tvmaze.CALLS.clear()
        self.tmp = tempfile.TemporaryDirectory()
        self.lane = os.path.join(self.tmp.name, "lane")
        self.dest = os.path.join(self.tmp.name, "dest")
        self.shows = os.path.join(self.tmp.name, "shows")
        os.makedirs(self.lane)
        os.makedirs(self.dest)
        os.makedirs(self.shows)
        self.cfg = os.path.join(self.tmp.name, "mnamer.json")
        self.state = os.path.join(self.tmp.name, "state")
        with open(self.cfg, "w", encoding="utf-8") as fh:
            json.dump(
                {"ignore": [], "movie_directory": self.dest, "episode_directory": self.dest},
                fh,
            )

    def tearDown(self):
        self.tmp.cleanup()

    def _run(self, fake, answers=(), extra=(), http_fn=None):
        it = iter(answers)
        out, err = io.StringIO(), io.StringIO()
        argv = [
            "--mnamer",
            "/bin/true",
            "--lane-dir",
            self.lane,
            "--config",
            self.cfg,
            "--shows-dir",
            self.shows,
            "--episode-format",
            FMT,
            "--replace-after",
            "{}",
            "--ascii",
            *extra,
        ]
        with mock.patch("subprocess.run", fake), mock.patch(
            "builtins.input", lambda *_: next(it)
        ), mock.patch(
            "media_provider._http_json", http_fn or canned_tvmaze.fake_http
        ), mock.patch.dict(os.environ, {"XDG_STATE_HOME": self.state}), redirect_stdout(
            out
        ), redirect_stderr(err):
            rc = mnamer_tools.main(argv)
        return rc, out.getvalue(), err.getvalue()

    def test_p1_real_capture_and_f4(self):
        recs, total = mnamer_tools.parse_mnamer_output(canned_tvmaze.CAPTURE)
        self.assertEqual(total, 2)
        self.assertEqual(len(recs), 2)
        self.assertEqual(recs[0]["status"], "matched")
        # F4: "no matches found" followed by guess "moving to" stays unmatched
        self.assertEqual(recs[1]["status"], "unmatched")
        self.assertIn("Some Movie (2019).mkv", recs[1]["destination"])

    def test_p2_crash_text(self):
        self.assertTrue(mnamer_tools.mnamer_crashed("foo\nCRASH REPORT BEGIN\nbar"))

    def test_s1_crash_rescan(self):
        _touch(os.path.join(self.lane, "Good.S01E01.mkv"))
        _touch(os.path.join(self.lane, "Bad 01.avi"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Good.S01E01.mkv": "matched", "Bad 01.avi": "crash"},
            dest_dir=self.dest,
        )
        with mock.patch("subprocess.run", fake), redirect_stderr(io.StringIO()):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        statuses = {r["basename"]: r["status"] for r in rows}
        self.assertEqual(statuses["Good.S01E01.mkv"], "matched")
        self.assertEqual(statuses["Bad 01.avi"], "unmatched")

    def test_s2_drift_returns_none(self):
        _touch(os.path.join(self.lane, "A.mkv"))

        def weird(argv, **_kw):
            return subprocess.CompletedProcess(argv, 0, stdout="totally new format\n", stderr="")

        with mock.patch("subprocess.run", weird), redirect_stderr(io.StringIO()):
            self.assertIsNone(mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg))

    def test_s3_empty_lane(self):
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest, empty=True)
        with mock.patch("subprocess.run", fake), redirect_stdout(io.StringIO()):
            self.assertEqual(mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg), [])

    def test_o1_y_moves_confirmed_only(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        _touch(os.path.join(self.lane, "Show 01.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"A.S01E01.mkv": "matched", "Show 01.mkv": "unmatched"},
            dest_dir=self.dest,
        )
        rc, _out, _err = self._run(fake, answers=["y", ""])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.lane, "Show 01.mkv")))
        self.assertEqual(len(fake.calls), 1)  # scan only: the move is ours
        _argv, kwargs = fake.calls[0]
        self.assertEqual(kwargs.get("stdin"), subprocess.DEVNULL)
        self.assertEqual(kwargs.get("timeout"), 900)

    def test_o2_c_is_an_unadvertised_alias(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        fake = fake_mnamer.FakeMnamer(verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest)
        # ask() hands the prompt to input(); the harness mock swallows it, so
        # capture the prompt argument directly.
        prompts = []
        answers = iter(["c"])

        def fake_input(prompt=""):
            prompts.append(prompt)
            return next(answers)

        argv = [
            "--mnamer", "/bin/true", "--lane-dir", self.lane, "--config", self.cfg,
            "--shows-dir", self.shows, "--episode-format", FMT, "--replace-after", "{}",
            "--ascii",
        ]
        with mock.patch("subprocess.run", fake), mock.patch(
            "builtins.input", fake_input
        ), mock.patch(
            "media_provider._http_json", canned_tvmaze.fake_http
        ), redirect_stdout(io.StringIO()):
            rc = mnamer_tools.main(argv)
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))
        joined = "".join(prompts)
        self.assertIn("[y / s / N / <rows>]", joined)
        self.assertNotIn("y / c", joined)

    def test_o3_decline_and_eof(self):
        p = _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        fake = fake_mnamer.FakeMnamer(verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest)
        rc, _out, _err = self._run(fake, answers=["n"])
        self.assertEqual(rc, 3)
        self.assertTrue(os.path.exists(p))

        def eof(*_):
            raise EOFError

        with mock.patch("subprocess.run", fake), mock.patch("builtins.input", eof), redirect_stdout(
            io.StringIO()
        ):
            rc2 = mnamer_tools.main(
                [
                    "--mnamer", "/bin/true", "--lane-dir", self.lane, "--config", self.cfg,
                    "--shows-dir", self.shows, "--episode-format", FMT, "--replace-after", "{}",
                ]
            )
        self.assertEqual(rc2, 3)

    def test_o4_empty_lane_main(self):
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, _out, _err = self._run(fake)
        self.assertEqual(rc, 0)

    def test_o5_no_prompt(self):
        p = _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        fake = fake_mnamer.FakeMnamer(verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest)
        rc, out, _err = self._run(fake, extra=["--no-prompt"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(p))
        self.assertIn("would import: 1 confirmed", out)

    def test_o6_duplicate_dest_demoted(self):
        os.makedirs(os.path.join(self.lane, "a"))
        os.makedirs(os.path.join(self.lane, "b"))
        _touch(os.path.join(self.lane, "a/Same.mkv"))
        _touch(os.path.join(self.lane, "b/Same.mkv"))
        fake = fake_mnamer.FakeMnamer(verdicts={"Same.mkv": "matched"}, dest_dir=self.dest)
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        statuses = sorted(r["status"] for r in rows)
        self.assertEqual(statuses, ["collision", "matched"])

    def test_o7_preview_destination_and_plain_sidecar(self):
        src = _touch(os.path.join(self.lane, "Show 01.mkv"), data=b"0123456789")
        sc = _touch(os.path.join(self.lane, "Show 01.srt"), data=b"subtitle")
        dst = os.path.join(self.dest, "Show/Season 01/Show - S01E01 - Pilot.mkv")

        confirmed = [{"source": src, "basename": "Show 01.mkv", "destination": dst}]
        out = io.StringIO()
        with redirect_stdout(out):
            moved, failed = mnamer_tools.move_confirmed(
                confirmed, self.lane, UI(ascii_mode=True)
            )
        self.assertEqual((moved, failed), (1, 0))
        self.assertTrue(os.path.exists(dst))
        self.assertFalse(os.path.exists(sc))
        self.assertTrue(os.path.exists(os.path.splitext(dst)[0] + ".srt"))
        self.assertNotIn("not moved", out.getvalue())

    def test_o8_missing_destination_counts_as_failed(self):
        src = _touch(os.path.join(self.lane, "Show 02.mkv"))
        confirmed = [{"source": src, "basename": "Show 02.mkv", "destination": None}]
        out = io.StringIO()
        with redirect_stdout(out):
            moved, failed = mnamer_tools.move_confirmed(
                confirmed, self.lane, UI(ascii_mode=True)
            )
        self.assertEqual((moved, failed), (0, 1))
        self.assertIn("no destination", out.getvalue())
        self.assertTrue(os.path.exists(src))

    def test_o9_same_basename_in_subfolders_both_move(self):
        a = _touch(os.path.join(self.lane, "a", "Same.mkv"), data=b"aaaa")
        b = _touch(os.path.join(self.lane, "b", "Same.mkv"), data=b"bbbbbb")
        dst_a = os.path.join(self.dest, "A.mkv")
        dst_b = os.path.join(self.dest, "B.mkv")
        confirmed = [
            {"source": a, "basename": "Same.mkv", "destination": dst_a},
            {"source": b, "basename": "Same.mkv", "destination": dst_b},
        ]
        with redirect_stdout(io.StringIO()):
            moved, failed = mnamer_tools.move_confirmed(
                confirmed, self.lane, UI(ascii_mode=True)
            )
        self.assertEqual((moved, failed), (2, 0))
        self.assertTrue(os.path.exists(dst_a))
        self.assertTrue(os.path.exists(dst_b))

    def test_s4_matched_multi_episode_demoted(self):
        _touch(os.path.join(self.lane, "Show.S01E01E02.mkv"))
        _touch(os.path.join(self.lane, "Other.S01E03.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E01E02.mkv": "matched", "Other.S01E03.mkv": "matched"},
            dest_dir=self.dest,
        )
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        by_name = {r["basename"]: r for r in rows}
        self.assertEqual(by_name["Show.S01E01E02.mkv"]["status"], "unmatched")
        self.assertIn("multi-episode", by_name["Show.S01E01E02.mkv"]["reason"])
        self.assertEqual(by_name["Other.S01E03.mkv"]["status"], "matched")

    def test_v1_target_exists_skips_group(self):
        a = _touch(os.path.join(self.lane, "a.mkv"))
        b = _touch(os.path.join(self.lane, "b.mkv"))
        taken = _touch(os.path.join(self.dest, "taken.mkv"))
        groups = [[(a, taken)], [(b, os.path.join(self.dest, "b.mkv"))]]
        out = io.StringIO()
        with redirect_stdout(out):
            moved, _sc, failed = media_doer.execute_moves(groups, UI(ascii_mode=True))
        self.assertEqual((moved, failed), (1, 1))
        self.assertIn("target exists", out.getvalue())
        self.assertTrue(os.path.exists(a))
        self.assertTrue(os.path.exists(os.path.join(self.dest, "b.mkv")))

    def test_v2_duplicate_destination_across_groups(self):
        a = _touch(os.path.join(self.lane, "a", "Same.mkv"))
        b = _touch(os.path.join(self.lane, "b", "Same.mkv"))
        dst = os.path.join(self.dest, "Same.mkv")
        groups = [[(a, dst)], [(b, dst)]]
        with redirect_stdout(io.StringIO()):
            moved, _sc, failed = media_doer.execute_moves(groups, UI(ascii_mode=True))
        self.assertEqual((moved, failed), (1, 1))
        self.assertTrue(os.path.exists(dst))
        self.assertTrue(os.path.exists(b))

    def test_s5_crashed_file_is_rescanned_not_lost(self):
        good = _touch(os.path.join(self.lane, "Good.S01E01.mkv"))
        bad = _touch(os.path.join(self.lane, "Bad 01.avi"))
        good_dst = os.path.join(self.dest, "Good.S01E01.mkv")

        def block(name, path, verdict=None):
            lines = [
                f'\nProcessing Episode "{name}" (3B)',
                path,
                "using tvmaze",
                "",
                "search parameters",
                " - series = X",
                "",
            ]
            if verdict:
                lines.append(f"moving to {verdict}")
            return "\n".join(lines) + "\n"

        def fake(argv, **_kwargs):
            target = argv[-1]
            if target == self.lane:
                out = block("Good.S01E01.mkv", good, good_dst)
                out += block("Bad 01.avi", bad)
                out += "CRASH REPORT BEGIN\n"
                return subprocess.CompletedProcess(argv, 1, stdout=out, stderr="")
            if target == bad:
                return subprocess.CompletedProcess(
                    argv,
                    1,
                    stdout=block("Bad 01.avi", bad) + "CRASH REPORT BEGIN\n",
                    stderr="",
                )
            return subprocess.CompletedProcess(
                argv, 0, stdout=block("Good.S01E01.mkv", good, good_dst), stderr=""
            )

        with mock.patch("subprocess.run", fake), redirect_stderr(io.StringIO()):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        by_name = {r["basename"]: r for r in rows}
        self.assertIn("Bad 01.avi", by_name)
        self.assertEqual(by_name["Bad 01.avi"]["status"], "unmatched")
        self.assertTrue(by_name["Bad 01.avi"].get("crashed"))
        self.assertEqual(by_name["Good.S01E01.mkv"]["status"], "matched")

    def test_s6_subtitle_owned_by_video_is_dropped(self):
        _touch(os.path.join(self.lane, "Show.S01E01.mkv"))
        _touch(os.path.join(self.lane, "Show.S01E01.de.srt"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E01.mkv": "matched", "Show.S01E01.de.srt": "matched"},
            dest_dir=self.dest,
        )
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        self.assertEqual([r["basename"] for r in rows], ["Show.S01E01.mkv"])

    def test_d1_duplicate_episode_in_batch_demoted(self):
        _touch(os.path.join(self.lane, "Show.S01E01.mkv"))
        _touch(os.path.join(self.lane, "Show.S01E01.mp4"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E01.mkv": "matched", "Show.S01E01.mp4": "matched"},
            dest_dir=self.dest,
        )
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        self.assertEqual(sorted(r["status"] for r in rows), ["collision", "matched"])

    def test_d2_existing_episode_in_library_demoted(self):
        _touch(os.path.join(self.lane, "Show.S01E02.mkv"))
        season_dir = os.path.join(self.dest, "Show", "Season 01")
        _touch(os.path.join(season_dir, "Show - S01E02 - Old Title.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E02.mkv": "matched"}, dest_dir=season_dir
        )
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        self.assertEqual(rows[0]["status"], "collision")
        self.assertIn("already in the library", rows[0]["reason"])

    def test_d3_existing_series_dir_reused_before_overview(self):
        _touch(os.path.join(self.lane, "Show.S01E03.mkv"))
        existing = os.path.join(self.dest, "Spongebob Squarepants")
        os.makedirs(existing)
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E03.mkv": "matched"},
            dest_dir=os.path.join(self.dest, "Spongebob SquarePants", "Season 01"),
        )
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        self.assertTrue(rows[0]["destination"].startswith(existing + "/"))

    def test_d4_late_subtitle_not_demoted_by_existing_video(self):
        _touch(os.path.join(self.lane, "Show.S01E02.de.srt"))
        season_dir = os.path.join(self.dest, "Show", "Season 01")
        _touch(os.path.join(season_dir, "Show - S01E02 - Old Title.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E02.de.srt": "matched"}, dest_dir=season_dir
        )
        with mock.patch("subprocess.run", fake):
            rows = mnamer_tools.scan_lane("/bin/true", self.lane, self.cfg)
        self.assertEqual(rows[0]["status"], "matched")

    def test_o14_subtitle_only_lane_imports(self):
        _touch(os.path.join(self.lane, "Show.S01E05.de.srt"))
        season_dir = os.path.join(self.dest, "Show", "Season 01")
        # Same stem as the subtitle destination: the player pairs them.
        _touch(os.path.join(season_dir, "Show.S01E05.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E05.de.srt": "matched"}, dest_dir=season_dir
        )
        rc, out, _err = self._run(fake, answers=["y"])
        self.assertEqual(rc, 0)
        self.assertNotIn("already in library", out)
        self.assertTrue(os.path.exists(os.path.join(season_dir, "Show.S01E05.de.srt")))

    def test_o10_s_skips_import_and_continues(self):
        p = _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest
        )
        rc, out, _err = self._run(fake, answers=["s"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(p))
        self.assertIn("skipped the confirmed import", out)

    def test_o11_remembered_pick_used_on_enter(self):
        _touch(os.path.join(self.lane, "Yakari 01.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, _out, _err = self._run(fake, answers=["1", "y", "y"])
        self.assertEqual(rc, 0)
        picks_file = os.path.join(self.state, "mnamer-tools", "picks.json")
        with open(picks_file, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh), {"yakari": {"id": 74191, "name": "Yakari"}})

        _touch(os.path.join(self.lane, "Yakari 02.avi"))
        rc2, out2, _err2 = self._run(fake, answers=["", "n", "y", "y"])
        self.assertEqual(rc2, 0)
        self.assertIn("remembered pick: Yakari [74191]", out2)
        self.assertTrue(
            os.path.exists(
                os.path.join(self.shows, "Yakari/Season 02/Yakari - S02E01 - Title 2x01.avi")
            )
        )

    def test_o13_declined_run_does_not_remember_pick(self):
        _touch(os.path.join(self.lane, "Yakari 01.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, _out, _err = self._run(fake, answers=["1", "y", "n"])
        self.assertEqual(rc, 0)
        self.assertFalse(
            os.path.exists(os.path.join(self.state, "mnamer-tools", "picks.json"))
        )

    def test_o15_partial_run_remembers_pick(self):
        for i in (1, 2, 3):
            _touch(os.path.join(self.lane, f"Yakari {i:02d}.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        # Season 1 declined, one file (a typed count) taken from season 2, the
        # rest left — the typed count re-asks season 2, hence the extra "n".
        rc, _out, _err = self._run(
            fake, answers=["1", "n", "1", "n", "n", "n", "n", "y"]
        )
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.lane, "Yakari 03.avi")))
        picks_file = os.path.join(self.state, "mnamer-tools", "picks.json")
        with open(picks_file, encoding="utf-8") as fh:
            self.assertEqual(json.load(fh), {"yakari": {"id": 74191, "name": "Yakari"}})

    def test_o12_subtitle_does_not_block_its_video(self):
        _touch(os.path.join(self.lane, "Show.S01E01.mkv"))
        _touch(os.path.join(self.lane, "Show.S01E01.de.srt"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"Show.S01E01.mkv": "matched", "Show.S01E01.de.srt": "matched"},
            dest_dir=self.dest,
        )
        rc, out, _err = self._run(fake, answers=["y"])
        self.assertEqual(rc, 0)
        self.assertNotIn("target exists", out)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "Show.S01E01.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.dest, "Show.S01E01.de.srt")))

    def test_g4_number_in_title_does_not_split_group(self):
        rows = [
            {"source": os.path.join(self.lane, "Die.3.Fragezeichen.05.mkv"), "media": "Episode"},
            {"source": os.path.join(self.lane, "Die.3.Fragezeichen.06.mkv"), "media": "Episode"},
        ]
        groups, manual = mnamer_tools.split_pickable(rows)
        self.assertEqual(manual, [])
        self.assertEqual(len(groups), 1)
        self.assertEqual(groups[0]["name"], "Die.3.Fragezeichen")
        self.assertEqual(len(groups[0]["files"]), 2)

    def test_g5_ambiguous_numbers_go_manual(self):
        rows = [
            {"source": os.path.join(self.lane, "Show.3.05.mkv"), "media": "Episode"},
            {"source": os.path.join(self.lane, "Show.4.06.mkv"), "media": "Episode"},
        ]
        groups, manual = mnamer_tools.split_pickable(rows)
        self.assertEqual(groups, [])
        self.assertEqual(len(manual), 2)
        self.assertIn("ambiguous", manual[0][1])

    def test_g6_movie_with_year_not_pickable(self):
        rows = [{"source": os.path.join(self.lane, "Cars.2.2011.mkv"), "media": "Movie"}]
        groups, manual = mnamer_tools.split_pickable(rows)
        self.assertEqual(groups, [])
        self.assertIn("movie", manual[0][1])

    def test_g7_language_suffixed_sidecar_not_manual(self):
        v = _touch(os.path.join(self.lane, "Yakari 95.avi"))
        sc = _touch(os.path.join(self.lane, "Yakari 95.de.srt"))
        rows = [
            {"source": v, "media": "Episode"},
            {"source": sc, "media": "Subtitle"},
        ]
        groups, manual = mnamer_tools.split_pickable(rows)
        self.assertEqual(len(groups), 1)
        self.assertNotIn(sc, [path for path, _reason in manual])

    def test_g8_audio_channel_count_does_not_split_group(self):
        rows = [
            {
                "source": os.path.join(self.lane, "Show.05.German.AAC.2.0.mkv"),
                "media": "Episode",
            }
        ]
        groups, manual = mnamer_tools.split_pickable(rows)
        self.assertEqual(manual, [])
        self.assertEqual(groups[0]["name"], "Show")

    def test_g9_bare_audio_channel_count_is_not_an_episode(self):
        rows = [
            {
                "source": os.path.join(self.lane, "Show.German.AAC.2.0.mkv"),
                "media": "Episode",
            }
        ]
        groups, manual = mnamer_tools.split_pickable(rows)
        self.assertEqual(groups, [])
        self.assertIn("no number", manual[0][1])

    def test_c1_count_left_excludes_ignored(self):
        _touch(os.path.join(self.lane, "A.mkv"))
        _touch(os.path.join(self.lane, "A.sample.mkv"))
        _touch(os.path.join(self.lane, "kinder", "B.mkv"))
        ignore = [r"(?:^|[/._ -])sample\.[^./]+$", r".*/kinder/.*"]
        self.assertEqual(mnamer_tools.count_left(self.lane, ignore), 1)

    def test_k1_k2_k3_k5_k6_picker_flow(self):
        _touch(os.path.join(self.lane, "Yakari 01.avi"))
        _touch(os.path.join(self.lane, "Yakari 02.avi"))
        f2 = _touch(os.path.join(self.lane, "Feuerwehrmann 03.mkv"))
        mv = _touch(os.path.join(self.lane, "Random Movie 2019.mkv"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        # FakeMnamer walks files sorted alphabetically: Feuerwehrmann first, then Yakari.
        rc, out, _err = self._run(fake, answers=["", "1", "y", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 02/Yakari - S02E01 - Title 2x01.avi"))
        )
        self.assertTrue(os.path.exists(f2))
        self.assertTrue(os.path.exists(mv))
        self.assertIn("left for manual handling", out)
        self.assertIn("Random Movie 2019.mkv", out)

    def test_k4_typed_id(self):
        _touch(os.path.join(self.lane, "Yakari 01.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, _out, _err = self._run(fake, answers=["i", "74191", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )

    def test_k7_provider_error_no_crash(self):
        p = _touch(os.path.join(self.lane, "Yakari 01.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, out, _err = self._run(fake, answers=["q"], http_fn=canned_tvmaze.fake_http_down)
        self.assertEqual(rc, 0)
        self.assertIn("TVMaze unreachable", out)
        self.assertTrue(os.path.exists(p))

    def _setup_g3_lane(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        _touch(os.path.join(self.lane, "B.S01E02.mkv"))
        _touch(os.path.join(self.lane, "Show 01.mkv"))
        return fake_mnamer.FakeMnamer(
            verdicts={
                "A.S01E01.mkv": "matched",
                "B.S01E02.mkv": "matched",
                "Show 01.mkv": "unmatched",
            },
            dest_dir=self.dest,
        )

    def test_g3_only_rows(self):
        fake = self._setup_g3_lane()
        rc, out, _err = self._run(fake, answers=["1", "", ""])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.lane, "B.S01E02.mkv")))
        self.assertIn("B.S01E02.mkv", out)
        self.assertIn('PICK 1/2 - series "Show"', out)
        self.assertIn('PICK 2/2 - series "B"', out)

    def test_g3_except_rows(self):
        fake = self._setup_g3_lane()
        rc, out, _err = self._run(fake, answers=["-1", "", ""])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "B.S01E02.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.lane, "A.S01E01.mkv")))
        self.assertIn("A.S01E01.mkv", out)

    def test_g3_range(self):
        fake = self._setup_g3_lane()
        rc, _out, _err = self._run(fake, answers=["1-2", ""])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.dest, "B.S01E02.mkv")))

    def test_g3_invalid_reasks(self):
        fake = self._setup_g3_lane()
        rc, out, _err = self._run(fake, answers=["9", "y", ""])
        self.assertEqual(rc, 0)
        self.assertIn("no confirmed row number 9", out)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.dest, "B.S01E02.mkv")))

    def test_g3_all_excluded(self):
        fake = self._setup_g3_lane()
        rc, _out, _err = self._run(fake, answers=["-1,2", "q"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.lane, "A.S01E01.mkv")))
        self.assertTrue(os.path.exists(os.path.join(self.lane, "B.S01E02.mkv")))

    def test_k5_q_leaves_rest(self):
        p1 = _touch(os.path.join(self.lane, "A 01.avi"))
        p2 = _touch(os.path.join(self.lane, "B 01.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        calls = []

        def fake_in(*_):
            calls.append(1)
            return "q"

        with mock.patch("subprocess.run", fake), mock.patch(
            "builtins.input", fake_in
        ), mock.patch(
            "media_provider._http_json", canned_tvmaze.fake_http
        ), redirect_stdout(io.StringIO()):
            rc = mnamer_tools.main(
                [
                    "--mnamer", "/bin/true", "--lane-dir", self.lane, "--config", self.cfg,
                    "--shows-dir", self.shows, "--episode-format", FMT, "--replace-after", "{}",
                    "--ascii",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(len(calls), 1)
        self.assertTrue(os.path.exists(p1))
        self.assertTrue(os.path.exists(p2))

    def test_k8_invalid_pick_reasks(self):
        _touch(os.path.join(self.lane, "Yakari 01.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, out, _err = self._run(fake, answers=["5", "1", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertIn("not a valid pick", out)
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )

    def test_k9_sidecar_not_manual(self):
        _touch(os.path.join(self.lane, "Yakari 95.avi"))
        _touch(os.path.join(self.lane, "Yakari 95.srt"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, out, _err = self._run(fake, answers=["1", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.avi"))
        )
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 01/Yakari - S01E01 - Title 1x01.srt"))
        )
        self.assertNotIn("left for manual handling", out)

    def test_k10_deselected_sxxexx_reaches_doer(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        _touch(os.path.join(self.lane, "Show.S02E03.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"A.S01E01.mkv": "matched", "Show.S02E03.mkv": "matched"},
            dest_dir=self.dest,
        )
        rc, out, _err = self._run(fake, answers=["1", "1", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))
        self.assertTrue(
            os.path.exists(os.path.join(self.shows, "Yakari/Season 02/Yakari - S02E03 - Title 2x03.mkv"))
        )
        self.assertNotIn("left for manual handling", out)

    def test_parse_selection_table(self):
        ps = mnamer_tools.parse_selection
        self.assertEqual(ps("y", 3), ("all", None))
        self.assertEqual(ps("c", 3), ("all", None))
        self.assertEqual(ps(None, 3), ("decline", None))
        self.assertEqual(ps("n", 3), ("decline", None))
        self.assertEqual(ps("", 3), ("decline", None))
        self.assertEqual(ps("1", 3), ("indices", {1}))
        self.assertEqual(ps("1,3", 3), ("indices", {1, 3}))
        self.assertEqual(ps("2-3", 3), ("indices", {2, 3}))
        self.assertEqual(ps("-1", 3), ("indices", {2, 3}))
        self.assertEqual(ps("-1-2", 3), ("indices", {3}))
        self.assertEqual(ps("1, 2-3", 3), ("indices", {1, 2, 3}))
        for bad in ("0", "4", "3-1", "no", "1,,2"):
            self.assertEqual(ps(bad, 3)[0], "error", msg=f"expected error for {bad!r}")

    def test_o16_overview_destination_gets_its_own_line(self):
        name = "A.Very.Long.Show.Name.S01E01.German.WEBDL.1080p.x264.mkv"
        _touch(os.path.join(self.lane, name))
        fake = fake_mnamer.FakeMnamer(verdicts={name: "matched"}, dest_dir=self.dest)
        with mock.patch.object(UI, "width", return_value=80):
            rc, out, _err = self._run(fake, answers=["n"])
        self.assertEqual(rc, 3)
        # Box rows are frame-wrapped, so match the stripped row content: the
        # numbered source row and its own destination sub-line.
        rows = [ln.strip(" |") for ln in out.splitlines()]
        self.assertIn("\\- 1) " + name, rows, out)
        self.assertIn("\\-> " + name, rows, out)

    def test_o17_search_asks_spaced_name_first_then_raw(self):
        self.assertEqual(mnamer_tools.search_query("Peep.Show"), "Peep Show")
        self.assertEqual(
            mnamer_tools.search_query("Die_3_Fragezeichen-Staffel"), "Die 3 Fragezeichen Staffel"
        )
        asked = []

        def http(url, params=None, headers=None, timeout=10):
            if not url.endswith("/search/shows"):
                return None
            asked.append(params["q"])
            shows = [
                {"id": 1, "name": "Peep Show", "premiered": "2003-01-01"},
                {"id": 2, "name": "Peep Show: Extra", "premiered": "2012-01-01"},
            ]
            if params["q"] == "Peep Show":
                return [{"score": 9, "show": shows[0]}]
            return [{"score": 5, "show": s} for s in shows]

        with mock.patch("media_provider._http_json", http):
            sugg = mnamer_tools.search_suggestions("Peep.Show", limit=3)
        self.assertEqual(asked, ["Peep Show", "Peep.Show"])
        self.assertEqual([s["id"] for s in sugg], ["1", "2"])

    def test_o18_old_picks_file_with_bare_ids_still_loads(self):
        picks_file = os.path.join(self.state, "mnamer-tools", "picks.json")
        os.makedirs(os.path.dirname(picks_file))
        with open(picks_file, "w", encoding="utf-8") as fh:
            json.dump({"yakari": 74191, "broken": "abc"}, fh)
        with mock.patch.dict(os.environ, {"XDG_STATE_HOME": self.state}):
            self.assertEqual(mnamer_tools.load_picks(), {"yakari": {"id": 74191, "name": ""}})

    def test_o19_underscore_names_reach_the_picker(self):
        _touch(os.path.join(self.lane, "Feuerwehrmann_Sam_05.mkv"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, out, _err = self._run(fake, answers=[""])
        self.assertEqual(rc, 0)
        self.assertIn('series "Feuerwehrmann_Sam"', out)
        self.assertNotIn("(None)", out)

    def test_o20_collision_reason_compares_sizes(self):
        season = os.path.join(self.dest, "Show", "Season 01")
        _touch(os.path.join(season, "Show - S01E01 - There.mkv"), b"x" * 3000)
        lane_file = _touch(os.path.join(self.lane, "Show 01.mkv"), b"y" * 1000)
        rows = [
            {
                "source": lane_file,
                "media": "Episode",
                "status": "matched",
                "destination": os.path.join(season, "Show - S01E01 - Title.mkv"),
                "basename": "Show 01.mkv",
            }
        ]
        mnamer_tools._demote_duplicate_episodes(rows)
        self.assertEqual(rows[0]["status"], "collision")
        self.assertIn(
            "already in the library (2.9 KB there vs 1000 B here: Show - S01E01 - There.mkv)",
            rows[0]["reason"],
        )

    def test_o21_pick_is_remembered_when_a_row_was_blocked(self):
        _touch(os.path.join(self.shows, "Yakari/Season 01/Yakari - S01E01 - Other cut.avi"))
        for n in (1, 2):
            _touch(os.path.join(self.lane, f"Yakari {n:02d}.avi"))
        fake = fake_mnamer.FakeMnamer(dest_dir=self.dest)
        rc, _out, _err = self._run(fake, answers=["1", "y", "y", "y"])
        self.assertEqual(rc, 0)
        self.assertTrue(
            os.path.exists(os.path.join(self.state, "mnamer-tools", "picks.json"))
        )
