import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import _harness  # noqa: F401
import canned_tvmaze
import fake_mnamer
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
        ), redirect_stdout(out), redirect_stderr(err):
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

    def test_o1_y_moves_confirmed_only_and_v3_kwargs(self):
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
        _argv, kwargs = fake.calls[1]
        self.assertEqual(kwargs.get("stdin"), subprocess.DEVNULL)
        self.assertNotIn("timeout", kwargs)

    def test_o2_c_accepts(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        fake = fake_mnamer.FakeMnamer(verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest)
        rc, _out, _err = self._run(fake, answers=["c"])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.exists(os.path.join(self.dest, "A.S01E01.mkv")))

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

    def test_o7_actual_destination_and_plain_sidecar(self):
        src = _touch(os.path.join(self.lane, "Show 01.mkv"), data=b"0123456789")
        sc = _touch(os.path.join(self.lane, "Show 01.srt"), data=b"subtitle")
        preview = os.path.join(self.dest, "Preview Name.mkv")
        actual = os.path.join(self.dest, "Different Name.mkv")

        def fake(argv, **_kwargs):
            os.makedirs(os.path.dirname(actual), exist_ok=True)
            shutil.move(src, actual)
            out = (
                'Processing Episode "Show 01.mkv" (10B)\n'
                f"{src}\n"
                "using tvmaze\n\n"
                "search parameters\n"
                " - series = Show\n"
                " - season = 1\n"
                " - episode = 1\n\n"
                f"moving to {actual}\n\n"
                "1 out of 1 files processed successfully\n"
            )
            return subprocess.CompletedProcess(argv, 0, stdout=out, stderr="")

        confirmed = [{"source": src, "basename": "Show 01.mkv", "destination": preview}]
        out = io.StringIO()
        with mock.patch("subprocess.run", fake), redirect_stdout(out):
            moved, failed = mnamer_tools.move_confirmed(
                "/bin/true", self.cfg, confirmed, self.lane, UI(ascii_mode=True)
            )
        self.assertEqual((moved, failed), (1, 0))
        self.assertTrue(os.path.exists(actual))
        self.assertFalse(os.path.exists(sc))
        self.assertTrue(os.path.exists(os.path.splitext(actual)[0] + ".srt"))
        self.assertNotIn("not moved", out.getvalue())

    def test_o8_unknown_destination_counts_as_failed(self):
        src = _touch(os.path.join(self.lane, "Show 02.mkv"), data=b"0123456789")

        def fake(argv, **_kwargs):
            # A delete-only "move": source gone, nothing at any destination.
            os.unlink(src)
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        confirmed = [
            {
                "source": src,
                "basename": "Show 02.mkv",
                "destination": os.path.join(self.dest, "Preview Name.mkv"),
            }
        ]
        out = io.StringIO()
        with mock.patch("subprocess.run", fake), redirect_stdout(out):
            moved, failed = mnamer_tools.move_confirmed(
                "/bin/true", self.cfg, confirmed, self.lane, UI(ascii_mode=True)
            )
        self.assertEqual((moved, failed), (0, 1))
        self.assertIn("not moved", out.getvalue())

    def test_o9_same_basename_in_subfolders_keyed_by_source(self):
        a = _touch(os.path.join(self.lane, "a", "Same.mkv"), data=b"aaaa")
        b = _touch(os.path.join(self.lane, "b", "Same.mkv"), data=b"bbbbbb")
        dst_a = os.path.join(self.dest, "A.mkv")
        dst_b = os.path.join(self.dest, "B.mkv")

        def fake(argv, **_kwargs):
            lines = []
            for src, dst in ((a, dst_a), (b, dst_b)):
                lines += [
                    f'Processing Episode "{os.path.basename(src)}" ({os.path.getsize(src)}B)',
                    src,
                    "using tvmaze",
                    "",
                    f"moving to {dst}",
                    "",
                ]
                shutil.move(src, dst)
            lines.append("2 out of 2 files processed successfully")
            return subprocess.CompletedProcess(argv, 0, stdout="\n".join(lines) + "\n", stderr="")

        confirmed = [
            {"source": a, "basename": "Same.mkv", "destination": os.path.join(self.dest, "PA.mkv")},
            {"source": b, "basename": "Same.mkv", "destination": os.path.join(self.dest, "PB.mkv")},
        ]
        out = io.StringIO()
        with mock.patch("subprocess.run", fake), redirect_stdout(out):
            moved, failed = mnamer_tools.move_confirmed(
                "/bin/true", self.cfg, confirmed, self.lane, UI(ascii_mode=True)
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

    def test_v1_skip_detected(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"))
        fake = fake_mnamer.FakeMnamer(
            verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest, mode="SKIP"
        )
        rc, out, _err = self._run(fake, answers=["y"])
        self.assertEqual(rc, 1)
        self.assertIn("not moved", out)

    def test_v2_truncate_detected(self):
        _touch(os.path.join(self.lane, "A.S01E01.mkv"), data=b"0123456789")
        fake = fake_mnamer.FakeMnamer(
            verdicts={"A.S01E01.mkv": "matched"}, dest_dir=self.dest, mode="TRUNCATE"
        )
        rc, out, _err = self._run(fake, answers=["y"])
        self.assertEqual(rc, 1)
        self.assertIn("size mismatch", out)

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
