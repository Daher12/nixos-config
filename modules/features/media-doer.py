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
import contextlib
import errno
import json
import os
import re
import shutil
import signal
import sys
import tempfile

import media_provider
from mnamer_ui import Box, UI

VIDEO_MASK = {"mkv", "mp4", "m4v", "avi", "ts", "wmv"}
SUBTITLE_MASK = {"srt", "ass", "ssa", "sub", "idx"}

_NAT_RE = re.compile(r"(\d+)")
_SXXEXX_RE = re.compile(r"(?i)(?:^|[\s._-])(?:s(\d{1,3})e(\d{1,3})|(\d{1,2})x(\d{2,3}))(?:[\s._-]|$)")
# The nested lookbehind keeps ordinary words ending in s/e ("Friends.05",
# "Maus.05") numberable while still rejecting a standalone "s.01"/"e.01"
# season/episode marker.
_OWN_NUM_RE = re.compile(r"(?:^|[\s._-])(?<!(?<!\w)[sSeE][._-])(\d{1,3})(?:[\s._-]|$)")
_YEAR_RE = re.compile(r"(?:^|[\s._-])(19\d{2}|20\d{2})(?:[\s._-]|$)")
_DATE_RE = re.compile(
    r"(?:^|[\s._-])(?:"
    r"(?:19\d{2}|20\d{2})[\s._-]\d{1,2}[\s._-]\d{1,2}"
    r"|\d{1,2}[\s._-]\d{1,2}[\s._-](?:19\d{2}|20\d{2})"
    r")(?:[\s._-]|$)"
)
# Numbers after the first release tag are quality/audio metadata
# ("1080p", "DTS.5.1", "H.264"), never episode numbers.
_RELEASE_TAG_RE = re.compile(
    r"(?i)(?:^|[\s._-])(?:"
    r"german|deutsch|englisch|english|multi|subbed|dubbed|"
    r"web(?:[-._ ]?(?:dl|rip))?|hdtv|bluray|blu-ray|bdrip|brrip|dvdrip|dvd[59]?|remux|uhd|"
    r"4k|2160p|1080[pi]|720p|576p|480p|"
    r"x264|x265|h\.?264|h\.?265|hevc|avc|xvid|divx|av1|"
    r"dts(?:[-._ ]?(?:hd|ma|x))*|(?:aac|e?ac3|ddp?\+?)[._ -]?[1-7][._][01]|"
    r"aac|ac3|eac3|truehd|atmos|flac|"
    r"(?:dd|ddp)[+]?[57][._][01]|[57][._]1|2[._]0|"
    r"10bit|8bit|hdr(?:10)?|"
    r"proper|repack|extended|uncut|unrated|remastered|directors?[._ ]?cut"
    r")(?=[\s._-]|$)"
)
_MULTI_EP_RE = re.compile(
    r"(?i)(?:^|[\s._-])(?:"
    r"s\d{1,3}e\d{1,3}(?:[._ -]?e\d{1,3}|[._ -]?s\d{1,3}e\d{1,3}|-\d{2,3})"
    r"|\d{1,2}x\d{2,3}(?:[._ -]?x\d{2,3}|[._ -]?\d{1,2}x\d{2,3}|-\d{2,3})"
    r")(?:[\s._-]|$)"
)
_SIDECAR_PART_RE = re.compile(r"(?:[a-z]{2,3}(?:[-_][a-z]{2,4})?|forced|sdh)", re.IGNORECASE)
# mnamer 2.7.2 utils.str_sanitize (MIT) removes these from generated names;
# mirroring it keeps doer and mnamer from splitting a show across folders.
_MNAME_ILLEGAL_RE = re.compile(r'[<>:"|?*&%=+@#`^]')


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


def is_ignored(path, patterns):
    """Whether a path matches one of the lane's ignore regexes."""
    return any(re.search(p, str(path), re.IGNORECASE) for p in patterns or ())


def is_multi_episode(path):
    """True for S01E01E02 / S01E01-E02 / S01E01-02 style releases."""
    stem = os.path.splitext(os.path.basename(path))[0]
    return bool(_MULTI_EP_RE.search(stem))


def collect_videos(folder, ignore_patterns=()):
    videos = []
    for entry in os.listdir(folder):
        full = os.path.join(folder, entry)
        if not os.path.isfile(full) or is_ignored(full, ignore_patterns):
            continue
        ext = entry.rsplit(".", 1)[-1].lower() if "." in entry else ""
        if ext in VIDEO_MASK:
            videos.append(full)
    return sorted(videos, key=natural_key)


def _is_sidecar_suffix(rest):
    """Language / forced / sdh suffix parts after the video stem ("de", "en.forced")."""
    parts = [p for p in rest.split(".") if p]
    return bool(parts) and all(_SIDECAR_PART_RE.fullmatch(p) for p in parts)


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
        # Exact stem plus language/forced suffixes ("name.de.srt",
        # "name.en.forced.srt") — mnamer leaves the plain-stem ones behind.
        # "Movie.Extended.srt" is a different cut, not Movie's subtitle.
        if e_ext.lstrip(".").lower() not in SUBTITLE_MASK:
            continue
        if e_stem == stem or (
            e_stem.startswith(stem + ".") and _is_sidecar_suffix(e_stem[len(stem) + 1 :])
        ):
            sidecars.append(full)
    return sidecars


def sidecar_destination(video_src, video_dst, sidecar_src):
    """Destination for a sidecar, keeping any language/forced suffix."""
    stem = os.path.splitext(os.path.basename(video_src))[0]
    suffix = os.path.basename(sidecar_src)[len(stem) :]
    if not suffix:
        suffix = os.path.splitext(sidecar_src)[1]
    return os.path.splitext(video_dst)[0] + suffix


def mask_release_tags(stem):
    """Blank release/quality tags out (same length) so their numbers are not read as episodes.

    Masking instead of truncating keeps numbers that follow a language word
    which is really part of the title ("The.English.05" -> 05).
    """
    return _RELEASE_TAG_RE.sub(lambda m: " " * len(m.group(0)), stem)


_STANDALONE_NUM_RE = re.compile(r"(?<!\w)\d{1,3}(?!\w)")


def episode_stem(stem):
    """Stem with release tags removed without losing the episode number.

    A standalone number before the first tag is the episode number, so the
    old truncation applies ("Show.05.German.AAC.2.0" -> "Show.05"). With no
    number before the tag, mask instead, so a language word that is part of
    the title keeps its number ("The.English.05" -> 05).
    """
    tag = _RELEASE_TAG_RE.search(stem)
    if tag and _STANDALONE_NUM_RE.search(stem[: tag.start()]):
        return stem[: tag.start()]
    return mask_release_tags(stem)


def parse_own_number(path):
    """Return (number, skip_reason) for a video file's basename."""
    stem = episode_stem(os.path.splitext(os.path.basename(path))[0])
    if _DATE_RE.search(stem):
        return None, "date-like name — skipped"
    m = _OWN_NUM_RE.search(stem)
    if m:
        return int(m.group(1)), None
    if _YEAR_RE.search(stem):
        return None, "date-like name — skipped"
    return None, "no number — skipped"


def _replace_slashes(text):
    return text.replace("/", "-").replace("\\", "-")


def _sanitize_component(text):
    base, ext = os.path.splitext(text)
    base = re.sub(r"\s+", " ", base)
    base = _MNAME_ILLEGAL_RE.sub("", base)
    return base.strip("-., ") + ext


def _sanitize_relpath(rel):
    return "/".join(_sanitize_component(p) for p in rel.split("/") if p)


def _fold_name(text):
    # \W is Unicode-aware, so "Ärger" and "Örger" (and "Shōgun" vs
    # "Shgun") no longer fold together.
    return re.sub(r"[\W_]+", "", text.casefold())


def existing_series_dir(dest_root, series):
    """Reuse an existing show folder that differs only in case/punctuation.

    mnamer title-cases provider names ("SpongeBob" -> "Spongebob") and strips
    punctuation; doer preserves them. Folding both names to lowercase
    alphanumerics makes the second importer land in the first one's folder.
    """
    try:
        entries = os.listdir(dest_root)
    except OSError:
        return series
    target = _fold_name(series)
    if not target:
        return series
    for entry in entries:
        path = os.path.join(dest_root, entry)
        if os.path.isdir(path) and _fold_name(entry) == target:
            return entry
    return series


def _apply_replace_after(text, replace_after):
    if not replace_after:
        return text
    for old, new in replace_after.items():
        text = text.replace(old, new)
    return text


def format_destination(dest_root, episode_format, series, season, episode, title, ext, replace_after):
    clean_series = _replace_slashes(series)
    clean_title = _replace_slashes(title or "")
    rel = episode_format.format(
        series=clean_series,
        season=season,
        episode=episode,
        title=clean_title,
        extension=ext.lstrip("."),
    )
    if not clean_title:
        rel = re.sub(r" - \.", ".", rel)
    # mnamer sanitizes after replace_after, so "@" -> "at" survives while
    # "&"/"%" etc. are removed. Doer keeps the same order and rules.
    rel = _apply_replace_after(rel, replace_after)
    parts = [p for p in _sanitize_relpath(rel).split("/") if p]
    if parts and episode_format.startswith("{series}"):
        parts[0] = existing_series_dir(dest_root, parts[0])
    return os.path.join(dest_root, *parts)


def move_file(src, dst):
    """Move src -> dst safely.

    Same filesystem: atomic os.replace. Cross-device: copy into a ".part"
    file next to dst, fsync + size-verify, then atomically replace it into
    place before unlinking src. A failed copy leaves neither a partial
    destination nor a deleted source.
    """
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    src_size = os.path.getsize(src)
    try:
        os.replace(src, dst)
        return
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
    fd, part = tempfile.mkstemp(dir=os.path.dirname(dst), suffix=".part")
    try:
        with open(src, "rb") as fin, os.fdopen(fd, "wb") as fout:
            shutil.copyfileobj(fin, fout, length=1024 * 1024)
            fout.flush()
            os.fsync(fout.fileno())
        copied = os.path.getsize(part)
        if copied != src_size:
            raise OSError(f"size mismatch after copy ({copied} != {src_size})")
        shutil.copystat(src, part)
        os.replace(part, dst)
    except BaseException:
        try:
            os.unlink(part)
        except OSError:
            pass
        raise
    os.unlink(src)


def _existing_episode(dst):
    """An existing library video with the same SxxExx as dst, if any."""
    se = parse_sxxexx(dst)
    if se is None:
        return None
    key = (se[0], se[1])
    directory = os.path.dirname(dst)
    try:
        entries = sorted(os.listdir(directory))
    except OSError:
        return None
    for entry in entries:
        full = os.path.join(directory, entry)
        if entry == os.path.basename(dst) or not os.path.isfile(full):
            continue
        if os.path.splitext(entry)[1].lstrip(".").lower() not in VIDEO_MASK:
            continue
        other = parse_sxxexx(entry)
        if other and (other[0], other[1]) == key:
            return full
    return None


def execute_moves(groups, ui):
    """Move pre-planned groups: [(src, dst), ...] with the video first.

    A group is skipped whole when a destination is taken or the library
    already has that SxxExx under another name/extension. SIGINT/SIGHUP are
    recorded while a group is moving and acted on between groups, so an
    interrupt cannot leave a half-applied group or ".part" file but still
    stops the batch before the next one.
    Returns (moved_videos, moved_sidecars, failed).
    """
    moved_videos = moved_sidecars = failed = 0
    claimed = set()
    caught = []
    prev = {
        sig: signal.signal(sig, lambda signum, _frame: caught.append(signum))
        for sig in (signal.SIGINT, signal.SIGHUP)
    }
    try:
        for group in groups:
            if caught:
                break
            taken = [d for _, d in group if os.path.lexists(d) or d in claimed]
            if taken:
                with contextlib.suppress(OSError):
                    print(ui.red(ui.clean(f"  {ui.g['fail']} target exists: {taken[0]}")))
                failed += 1
                continue
            first_dst = group[0][1]
            if os.path.splitext(first_dst)[1].lstrip(".").lower() in VIDEO_MASK:
                existing = _existing_episode(first_dst)
                if existing:
                    with contextlib.suppress(OSError):
                        print(
                            ui.red(
                                ui.clean(
                                    f"  {ui.g['fail']} episode already in library: {existing}"
                                )
                            )
                        )
                    failed += 1
                    continue
            claimed.update(d for _, d in group)
            for i, (src, dst) in enumerate(group):
                try:
                    move_file(src, dst)
                    if i == 0:
                        moved_videos += 1
                    else:
                        moved_sidecars += 1
                    with contextlib.suppress(OSError):
                        print(
                            ui.green(
                                ui.clean(f"  {ui.g['ok']} {os.path.basename(src)} → {dst}")
                            )
                        )
                except OSError as exc:
                    failed += 1
                    with contextlib.suppress(OSError):
                        print(
                            ui.red(
                                ui.clean(f"  {ui.g['fail']} {os.path.basename(src)}: {exc}")
                            )
                        )
                    break
    finally:
        for sig, handler in prev.items():
            signal.signal(sig, handler)
    if caught:
        raise KeyboardInterrupt
    return moved_videos, moved_sidecars, failed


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


def run_doer(
    show_id,
    files,
    dest_root,
    episode_format,
    replace_after,
    ui,
    ignore_patterns=None,
):
    """Core doer pipeline, callable both from CLI and from mnamer-tools picker.

    Returns exit code: 0 ran / nothing to do, 3 declined, 1 failure.
    """
    videos = sorted(
        [
            f
            for f in files
            if os.path.splitext(f)[1].lstrip(".").lower() in VIDEO_MASK
            and not is_ignored(f, ignore_patterns)
        ],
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
        if is_multi_episode(v):
            skipped.append((v, "multi-episode file — manual handling"))
            print(ui.dim(ui.clean(f"  {os.path.basename(v)}: multi-episode file — skipped")))
            continue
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
    if nums and nums != list(range(nums[0], nums[0] + len(nums))):
        shown = ", ".join(str(n) for n in nums)
        print(
            ui.amber(
                f"WARNING: file numbers are not consecutive ({shown}) — "
                "episodes will be numbered by position"
            )
        )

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

    # One group per video: the video plus its same-stem sidecars.
    groups = []
    for vpath, s_num, e_num, title in assignments:
        _stem, ext = os.path.splitext(vpath)
        dst = format_destination(
            dest_root, episode_format, show["name"], s_num, e_num, title, ext, replace_after
        )
        group = [(vpath, dst)]
        for sc in find_sidecars(vpath):
            group.append((sc, sidecar_destination(vpath, dst, sc)))
        groups.append(group)

    moved_videos, moved_sidecars, failed = execute_moves(groups, ui)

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
    p.add_argument(
        "--ignore",
        default=os.environ.get("DOER_IGNORE", "[]"),
        help="JSON array of ignore regexes (default: DOER_IGNORE)",
    )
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
    try:
        args.ignore_patterns = json.loads(args.ignore)
    except json.JSONDecodeError as exc:
        p.error(f"invalid --ignore JSON: {exc}")
    if not isinstance(args.ignore_patterns, list) or not all(
        isinstance(p, str) for p in args.ignore_patterns
    ):
        p.error("--ignore must be a JSON array of regex strings")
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
    videos = collect_videos(folder, args.ignore_patterns)
    return run_doer(
        args.show_id,
        videos,
        dest_root,
        args.episode_format,
        args.replace_after_map,
        ui,
        ignore_patterns=args.ignore_patterns,
    )


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
