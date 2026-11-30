#!/usr/bin/env python3
# media-doer — independent episode renamer & mover (no mnamer dependency).
#
# Usage: doer <tvmaze-id> [folder] [--ascii]
#
# Numbering rule: inside each confirmed season chunk, episodes are numbered
# by position starting at 1 (or <start> when answered `<count>:<start>`).
# Each file is moved straight to its final library destination (os.replace,
# falling back to copy + fsync + size verify + unlink on EXDEV).
# Files with an explicit SxxExx / 1x02 name are placed directly from the file name (no season prompt).

import argparse
import errno
import json
import os
import re
import shutil
import signal
import sys

import media_provider
from mnamer_ui import Box, UI

VIDEO_MASK = {"mkv", "mp4", "m4v", "avi", "ts", "wmv"}
SUBTITLE_MASK = {"srt", "ass", "ssa", "sub", "idx"}

_NAT_RE = re.compile(r"(\d+)")
_SXXEXX_RE = re.compile(r"(?i)(?:^|[\s._-])(?:s(\d{1,3})e(\d{1,3})|(\d{1,3})x(\d{1,3}))(?:[\s._-]|$)")
_OWN_NUM_RE = re.compile(r"(?:^|[\s._-])(?<![sS][._-])(?<![eE][._-])(\d{1,3})(?:[\s._-]|$)")
_YEAR_RE = re.compile(r"(?:^|[\s._-])(19\d{2}|20\d{2})(?:[\s._-]|$)")
_HOSTILE_RE = re.compile(r'[<>:"|?*\\]')


def parse_sxxexx(path):
    """(season, episode, marker_start) for an explicit SxxExx / 1x02 name, else None."""
    stem = os.path.splitext(os.path.basename(path))[0]
    m = _SXXEXX_RE.search(stem)
    if not m:
        return None
    if m.group(1) is not None:
        return int(m.group(1)), int(m.group(2)), m.start()
    return int(m.group(3)), int(m.group(4)), m.start()


def natural_key(path):
    name = os.path.basename(path).lower()
    return [int(p) if p.isdigit() else p for p in _NAT_RE.split(name)]


def collect_videos(folder):
    videos = []
    for entry in os.listdir(folder):
        full = os.path.join(folder, entry)
        if not os.path.isfile(full):
            continue
        ext = entry.rsplit(".", 1)[-1].lower() if "." in entry else ""
        if ext in VIDEO_MASK:
            videos.append(full)
    return sorted(videos, key=natural_key)


def find_sidecars(video_path):
    directory = os.path.dirname(video_path)
    stem, _ext = os.path.splitext(os.path.basename(video_path))
    sidecars = []
    try:
        entries = sorted(os.listdir(directory))
    except OSError:
        return sidecars
    for entry in entries:
        full = os.path.join(directory, entry)
        if full == video_path or not os.path.isfile(full):
            continue
        e_stem, e_ext = os.path.splitext(entry)
        if e_stem == stem and e_ext.lstrip(".").lower() in SUBTITLE_MASK:
            sidecars.append(full)
    return sidecars


def parse_own_number(path):
    """Return (number, skip_reason) for a video file's basename."""
    stem = os.path.splitext(os.path.basename(path))[0]
    if _YEAR_RE.search(stem):
        return None, "date-like name — skipped"
    m = _OWN_NUM_RE.search(stem)
    if not m:
        return None, "no number — skipped"
    return int(m.group(1)), None


def _sanitize(text):
    return _HOSTILE_RE.sub("", text).strip()


def _apply_replace_after(text, replace_after):
    if not replace_after:
        return text
    for old, new in replace_after.items():
        text = text.replace(old, new)
    return text


def format_destination(dest_root, episode_format, series, season, episode, title, ext, replace_after):
    clean_series = _sanitize(series)
    clean_title = _sanitize(title or "")
    rel = episode_format.format(
        series=clean_series,
        season=season,
        episode=episode,
        title=clean_title,
        extension=ext.lstrip("."),
    )
    if not clean_title:
        rel = re.sub(r" - \.", ".", rel)
    rel = _apply_replace_after(rel, replace_after)
    return os.path.join(dest_root, rel)


def _move_file(src, dst):
    """Move src -> dst safely. Uses os.replace; on EXDEV copies + fsync + size verify + unlink."""
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    src_size = os.path.getsize(src)
    try:
        os.replace(src, dst)
        return
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
    try:
        with open(src, "rb") as fin, open(dst, "wb") as fout:
            shutil.copyfileobj(fin, fout, length=1024 * 1024)
            fout.flush()
            os.fsync(fout.fileno())
        dst_size = os.path.getsize(dst)
        if dst_size != src_size:
            raise OSError(f"size mismatch after copy ({dst_size} != {src_size})")
        os.unlink(src)
    except Exception:
        try:
            if os.path.exists(dst):
                os.unlink(dst)
        except OSError:
            pass
        raise


def _parse_season_answer(ans, default_count):
    """Parse season confirmation input.

    Returns ("take", count, start) | ("skip", 0, 0) | None (invalid).
    """
    if ans == "y":
        return ("take", default_count, 1)
    if ans == "n":
        return ("skip", 0, 0)
    if ":" in ans:
        parts = ans.split(":", 1)
        if parts[0].isdigit() and parts[1].isdigit():
            c, st = int(parts[0]), int(parts[1])
            if c > 0 and st > 0:
                return ("take", c, st)
        return None
    if ans.isdigit():
        c = int(ans)
        if c > 0:
            return ("take", c, 1)
    return None


def _fmt_years(premiered, ended):
    p = (premiered or "")[:4]
    e = (ended or "")[:4]
    if p and e:
        return f" ({p}–{e})"
    if p:
        return f" ({p}–)"
    return ""


def run_doer(show_id, files, dest_root, episode_format, replace_after, ui):
    """Core doer pipeline, callable both from CLI and from mnamer-tools picker.

    Returns exit code: 0 ran / nothing to do, 3 declined, 1 failure.
    """
    videos = sorted(
        [f for f in files if os.path.splitext(f)[1].lstrip(".").lower() in VIDEO_MASK],
        key=natural_key,
    )
    if not videos:
        print(ui.dim("no video files found — nothing to do"))
        return 0

    print(ui.bold(f"{len(videos)} files, in this order:"))
    for v in videos[:10]:
        print(f"  {os.path.basename(v)}")
    if len(videos) > 10:
        print(ui.dim(ui.clean(f"  … {len(videos) - 10} more")))

    try:
        show = media_provider.get_show(show_id)
    except media_provider.ProviderError as exc:
        print(ui.red(f"TVMaze error: {exc}"))
        return 1
    if show is None:
        print(ui.red(f"TVMaze has no show {show_id}"))
        return 1

    seasons = show["seasons"]
    years = _fmt_years(show.get("premiered"), show.get("ended"))
    print(
        ui.bold(
            ui.clean(f"{show['name']}{years}, {len(seasons)} seasons on TVMaze")
        )
    )

    preassigned = []
    numbered = []
    skipped = []
    for v in videos:
        se = parse_sxxexx(v)
        if se is not None:
            s_num, e_num, _pos = se
            preassigned.append((v, s_num, e_num))
            print(
                ui.dim(
                    ui.clean(
                        f"  {os.path.basename(v)}: S{s_num:02d}E{e_num:02d} from the file name"
                    )
                )
            )
            continue
        num, reason = parse_own_number(v)
        if num is None:
            skipped.append((v, reason))
            print(ui.dim(ui.clean(f"  {os.path.basename(v)}: {reason}")))
        else:
            numbered.append((v, num))

    if not preassigned and not numbered:
        print(ui.dim(ui.clean(f"moved: 0 — skipped: {len(skipped)}")))
        return 0

    nums = [n for _, n in numbered]
    if any(b <= a for a, b in zip(nums, nums[1:])):
        print(ui.amber("WARNING: file numbers are not strictly increasing in sorted order"))

    try:
        episodes = media_provider.get_episodes(show_id)
    except media_provider.ProviderError as exc:
        print(ui.red(f"TVMaze error: {exc}"))
        return 1

    assignments = []  # (video_path, season, ep_num, title)
    idx = 0
    for season_num in sorted(seasons):
        if idx >= len(numbered):
            break
        tv_count = seasons[season_num]
        while True:
            cur_path, cur_own = numbered[idx]
            rem = len(numbered) - idx
            take_default = min(tv_count, rem)
            box = Box(ui, f"SEASON {season_num}", count=f"{rem} left")
            box.plain(
                f"TVMaze has {tv_count} episodes. Next file: \"{os.path.basename(cur_path)}\" (no. {cur_own})."
            )
            box.flush()
            ans = box.ask(
                f"Rename the next {take_default} files to season {season_num}, numbered from 1? [y / n / <count> / <count>:<start>]",
                short=f"Season {season_num} ({take_default} files)? [y/n/count/count:start]",
            )
            if ans is None:
                print(ui.dim(ui.clean("declined — nothing was changed")))
                return 3
            parsed = _parse_season_answer(ans, take_default)
            if parsed is None:
                print(ui.amber("invalid answer — use y, n, <count>, or <count>:<start>"))
                continue
            action, count, start = parsed
            if action == "skip":
                break
            chunk = numbered[idx : idx + count]
            for offset, (vpath, _own) in enumerate(chunk):
                ep_num = start + offset
                title = episodes.get((season_num, ep_num), "")
                assignments.append((vpath, season_num, ep_num, title))
            idx += len(chunk)
            break

    while idx < len(numbered):
        vpath, _own = numbered[idx]
        skipped.append((vpath, "skipped (no season left on TVMaze)"))
        idx += 1

    assignments = [
        (v, s, e, episodes.get((s, e), "")) for v, s, e in preassigned
    ] + assignments

    if not assignments:
        print(ui.dim(ui.clean(f"moved: 0 — skipped: {len(skipped)}")))
        return 0

    plan_box = Box(ui, "RENUMBER PLAN", count=len(assignments))
    for i, (vpath, s_num, e_num, title) in enumerate(assignments):
        t_label = title if title else "(no title on TVMaze)"
        plan_box.row(
            f"{os.path.basename(vpath)} → S{s_num:02d}E{e_num:02d} · {t_label}",
            last=(i == len(assignments) - 1),
        )
    plan_box.flush()
    ans = plan_box.ask(f"rename and move these {len(assignments)} files? [y/N]")
    if ans != "y":
        print(ui.dim(ui.clean("declined — nothing was changed")))
        return 3

    # Build full move plan (videos + same-stem sidecars) and pre-check collisions.
    moves = []  # (src, dst, is_sidecar)
    seen_dsts = set()
    for vpath, s_num, e_num, title in assignments:
        _stem, ext = os.path.splitext(vpath)
        dst = format_destination(
            dest_root, episode_format, show["name"], s_num, e_num, title, ext, replace_after
        )
        moves.append((vpath, dst, False))
        for sc in find_sidecars(vpath):
            _sc_stem, sc_ext = os.path.splitext(sc)
            sc_dst = os.path.splitext(dst)[0] + sc_ext
            moves.append((sc, sc_dst, True))

    for _src, dst, _is_sc in moves:
        if os.path.exists(dst) or dst in seen_dsts:
            print(ui.red(ui.clean(f"target already exists: {dst} — nothing moved")))
            return 1
        seen_dsts.add(dst)

    moved_videos = 0
    moved_sidecars = 0
    failed = 0
    prev_sigint = signal.getsignal(signal.SIGINT)
    try:
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        for src, dst, is_sc in moves:
            try:
                _move_file(src, dst)
                if is_sc:
                    moved_sidecars += 1
                else:
                    moved_videos += 1
                print(ui.green(ui.clean(f"  {ui.g['ok']} {os.path.basename(src)} → {dst}")))
            except OSError as exc:
                failed += 1
                print(ui.red(ui.clean(f"  {ui.g['fail']} {os.path.basename(src)}: {exc}")))
    finally:
        signal.signal(signal.SIGINT, prev_sigint)

    sc_part = f" (+{moved_sidecars} sidecar(s))" if moved_sidecars else ""
    skip_summary = ", ".join(f"{os.path.basename(p)} ({r})" for p, r in skipped)
    tail = f" ({skip_summary})" if skip_summary else ""
    print(ui.bold(ui.clean(f"moved: {moved_videos}{sc_part} — skipped: {len(skipped)}{tail}")))
    return 1 if failed else 0


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="doer",
        description="Rename and move a folder's episode files using a TVMaze show id.",
    )
    p.add_argument("show_id", help="TVMaze show id (e.g. 74191)")
    p.add_argument("folder", nargs="?", default=".", help="Target folder (default: cwd)")
    p.add_argument("--ascii", action="store_true", help="Pure-ASCII glyphs")
    p.add_argument("--shows-dir", default=os.environ.get("DOER_SHOWS_DIR"))
    p.add_argument("--kinder-shows-dir", default=os.environ.get("DOER_KINDER_SHOWS_DIR"))
    p.add_argument("--kinder-lane", default=os.environ.get("DOER_KINDER_LANE"))
    p.add_argument("--episode-format", default=os.environ.get("DOER_EPISODE_FORMAT"))
    p.add_argument("--replace-after", default=os.environ.get("DOER_REPLACE_AFTER"))
    args = p.parse_args(argv)
    missing = [
        name
        for name, val in (
            ("--shows-dir / DOER_SHOWS_DIR", args.shows_dir),
            ("--kinder-shows-dir / DOER_KINDER_SHOWS_DIR", args.kinder_shows_dir),
            ("--kinder-lane / DOER_KINDER_LANE", args.kinder_lane),
            ("--episode-format / DOER_EPISODE_FORMAT", args.episode_format),
            ("--replace-after / DOER_REPLACE_AFTER", args.replace_after),
        )
        if val is None
    ]
    if missing:
        p.error("missing required configuration: " + ", ".join(missing))
    try:
        args.replace_after_map = json.loads(args.replace_after)
    except json.JSONDecodeError as exc:
        p.error(f"invalid --replace-after JSON: {exc}")
    if not isinstance(args.replace_after_map, dict):
        p.error("--replace-after must be a JSON object")
    return args


def main(argv=None):
    args = parse_args(argv)
    ui = UI(ascii_mode=args.ascii)
    folder = os.path.abspath(args.folder)
    if not os.path.isdir(folder):
        print(f"doer: not a directory: {folder}", file=sys.stderr)
        return 1
    kinder_lane = os.path.abspath(args.kinder_lane)
    in_kinder = folder == kinder_lane or folder.startswith(kinder_lane + os.sep)
    dest_root = args.kinder_shows_dir if in_kinder else args.shows_dir
    videos = collect_videos(folder)
    return run_doer(
        args.show_id,
        videos,
        dest_root,
        args.episode_format,
        args.replace_after_map,
        ui,
    )


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
