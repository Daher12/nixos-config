#!/usr/bin/env python3
# mnamer-tools — lane overview + confirmed import + 3-suggestion series picker.
#
# Output-format contract (verified against mnamer 2.7.2 frontends.py, 2026-11-30):
#   Per file: `\nProcessing <Type> "<basename>" (<size>)`, absolute source path,
#   `using <provider>`, `search parameters` block (` - key = value`), then one
#   verdict: `moving to <dest>` | `no matches found` / `network error` (followed
#   by `skipping (--no-guess)` when no_guess=true, or a guess `moving to` when
#   no_guess=false — kept unmatched per F4) | `skipping (--no-overwrite)` |
#   `skipping (subtitle language can't be detected)` | `skipping (source and
#   destination paths are the same)`. Footer: `N out of M files processed
#   successfully`. Empty lane: `no media files found`. Crash: `CRASH REPORT BEGIN`
#   (defensive rescan — mnamer 2.6.0 crashed on some names; 2.7.2 guards the
#   language parse in target.py).
#
# Exit codes: 0 ran / nothing to do · 3 declined at confirm · 1 failure · 130 interrupted.

import argparse
import json
import os
import re
import subprocess
import sys

import media_doer
import media_provider
from mnamer_ui import Box, UI

MASK = {"mkv", "mp4", "m4v", "avi", "ts", "wmv", "srt", "ass", "ssa", "sub", "idx"}
_YEAR_IN_NAME = re.compile(r"(?<![\w])(?:19|20)\d{2}(?![\w])")
_EPS_RE = re.compile(r"(?i)(?:^|[\s._-])s(\d{1,3})e(\d{1,3})(?:[\s._-]|$)")


def eprint(*a):
    print(*a, file=sys.stderr)


def crawl_media(dirp):
    """basename -> [absolute paths], the same mask mnamer crawls with."""
    found = {}
    for root, _dirs, files in os.walk(dirp):
        for f in files:
            if f.rsplit(".", 1)[-1].lower() in MASK:
                found.setdefault(f, []).append(os.path.join(root, f))
    return found


def count_left(dirp, ignore_patterns=()):
    """Media-mask files mnamer would still process (ignored paths excluded)."""
    n = 0
    for root, _dirs, files in os.walk(dirp):
        for f in files:
            if f.rsplit(".", 1)[-1].lower() not in MASK:
                continue
            if is_ignored(os.path.join(root, f), ignore_patterns):
                continue
            n += 1
    return n


def lane_ignore(config_path):
    """The lane config's `ignore` regexes."""
    try:
        with open(config_path, encoding="utf-8") as fh:
            return [p for p in json.load(fh).get("ignore", []) if p]
    except Exception:
        return []


def is_ignored(path, patterns):
    return any(re.search(p, str(path), re.IGNORECASE) for p in patterns)


def library_roots(config_path):
    """(movie_root, episode_root) from the lane's generated mnamer config."""
    try:
        with open(config_path, encoding="utf-8") as fh:
            cfg = json.load(fh)
        return cfg.get("movie_directory"), cfg.get("episode_directory")
    except Exception:
        return None, None


def lib_rel(path, roots):
    """Path relative to whichever library root contains it (display)."""
    for root in roots or ():
        if root:
            root = root.rstrip("/")
            if path.startswith(root + "/"):
                return path[len(root) + 1 :]
    return path


def parse_mnamer_output(text):
    """Parse `--test --batch --verbose --no-style` output into records.

    F4: a `moving to` line following `no matches found` or `network error`
    inside one record is a guess (no_guess=false), not a provider match —
    record the destination but keep status = "unmatched".
    """
    records = []
    cur = None
    for raw in text.splitlines():
        line = raw.rstrip()
        m = re.match(r'^Processing .*?"(.+)" \(([^)]*)\)$', line)
        if m:
            cur = {
                "basename": m.group(1),
                "size": m.group(2),
                "source": None,
                "media": line.split('"')[0].replace("Processing", "").strip(),
                "status": None,
                "destination": None,
                "reason": None,
            }
            records.append(cur)
            continue
        if cur is None:
            continue
        if cur["source"] is None and line.startswith("/") and os.path.exists(line):
            cur["source"] = line
            continue
        m = re.match(r"^moving to (.+)$", line)
        if m:
            cur["destination"] = m.group(1)
            if cur["status"] != "unmatched":
                cur["status"] = "matched"
            continue
        m = re.match(r"^skipping \((.+)\)$", line)
        if m:
            cur["reason"] = m.group(1)
            if "no-guess" in m.group(1):
                cur["status"] = "unmatched"
            elif "no-overwrite" in m.group(1):
                cur["status"] = "collision"
            else:
                cur["status"] = "skipped"
            continue
        if line in ("no matches found", "network error"):
            cur["status"], cur["reason"] = "unmatched", line
            continue
    totals = re.search(r"(\d+) out of (\d+) files processed", text)
    return records, (int(totals.group(2)) if totals else None)


def fill_sources(records, lane_dir):
    """Backfill sources for records where verbose printed no path."""
    pool = crawl_media(lane_dir)
    for rec in records:
        if rec["source"] is None:
            cands = pool.get(rec["basename"], [])
            if cands:
                rec["source"] = cands.pop(0)
            else:
                rec["source"] = os.path.join(lane_dir, rec["basename"])


def run_mnamer_test(mnamer, config, target, verbose=True, extra=None):
    argv = [mnamer, "--config-path", config, "--test", "--batch"]
    if verbose:
        argv.append("--verbose")
    argv += ["--no-style"]
    if extra:
        argv += extra
    argv += target if isinstance(target, list) else [target]
    try:
        proc = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            stdin=subprocess.DEVNULL,
            timeout=900,
        )
    except subprocess.TimeoutExpired:
        eprint(f"  mnamer timed out after 900s: {target}")
        return None
    if proc.returncode != 0 and not proc.stdout.strip():
        eprint(f"  mnamer exited {proc.returncode}: {proc.stderr.strip()[:300]}")
    return proc.stdout


def mnamer_crashed(text):
    return "CRASH REPORT BEGIN" in text


def _crash_record(path, reason="mnamer crashed parsing this file"):
    return {
        "basename": os.path.basename(path),
        "size": None,
        "source": path,
        "media": "",
        "status": "unmatched",
        "destination": None,
        "reason": reason,
        "crashed": True,
    }


def reuse_existing_series_dirs(records, config):
    """Point mnamer episode destinations at an existing show folder.

    mnamer title-cases and strips punctuation, so a second import can land
    in a parallel folder ("Spongebob" next to "SpongeBob"). doer already
    reuses the existing folder; do it here too, before the overview.
    """
    _movie_root, episode_root = library_roots(config)
    if not episode_root:
        return
    root = episode_root.rstrip("/")
    for r in records:
        dst = r.get("destination")
        if r["status"] != "matched" or r.get("media") != "Episode" or not dst:
            continue
        if not dst.startswith(root + "/"):
            continue
        head, sep, tail = dst[len(root) + 1 :].partition("/")
        existing = media_doer.existing_series_dir(root, head)
        if sep and existing != head:
            r["destination"] = os.path.join(root, existing, tail)


def _episode_key(name):
    m = _EPS_RE.search(os.path.basename(name))
    return (int(m.group(1)), int(m.group(2))) if m else None


def _demote_duplicate_episodes(records):
    """Flag batch duplicates and episodes already present in the library."""
    seen = {}
    for r in records:
        if r["status"] != "matched" or r.get("media") != "Episode" or not r.get("destination"):
            continue
        # A late subtitle is not a duplicate of its video: the video check
        # below would reject it just because the episode is already there.
        if os.path.splitext(r["destination"])[1].lstrip(".").lower() not in media_doer.VIDEO_MASK:
            continue
        key = _episode_key(r["destination"])
        if key is None:
            continue
        season_dir = os.path.dirname(r["destination"])
        batch_key = (season_dir, key)
        if batch_key in seen:
            r["status"] = "collision"
            r["reason"] = f"duplicate episode S{key[0]:02d}E{key[1]:02d} in this batch"
            continue
        seen[batch_key] = r
        try:
            entries = os.listdir(season_dir)
        except OSError:
            entries = []
        hit = next(
            (
                e
                for e in entries
                if _episode_key(e) == key
                and os.path.splitext(e)[1].lstrip(".").lower() in media_doer.VIDEO_MASK
            ),
            None,
        )
        if hit:
            r["status"] = "collision"
            r["reason"] = (
                f"S{key[0]:02d}E{key[1]:02d} already in the library "
                f"({media_doer.size_comparison(os.path.join(season_dir, hit), r.get('source'))}: {hit})"
            )


def scan_lane(mnamer, lane_dir, config):
    """Scan lane_dir with mnamer --test. Returns list of rows, or None on format drift."""
    if count_left(lane_dir, lane_ignore(config)) == 0:
        print("no media files in lane")
        return []

    scan_out = run_mnamer_test(mnamer, config, lane_dir)
    if scan_out is None:
        return None
    crashed_scan = mnamer_crashed(scan_out)
    safe_recs, _total = parse_mnamer_output(scan_out)
    fill_sources(safe_recs, lane_dir)

    if not safe_recs and not crashed_scan and "no media files found" not in scan_out:
        print("mnamer output not recognized — re-verify the parser", file=sys.stderr)
        return None

    if crashed_scan:
        eprint("   note: mnamer crashed on this lane — rescanning file by file")
        # A record cut off by the crash has a source but no verdict. Drop it
        # so its file is rescanned below instead of vanishing from every
        # overview bucket.
        safe_recs = [r for r in safe_recs if r["status"] is not None]
        seen = {
            os.path.realpath(r["source"])
            for r in safe_recs
            if r["source"] and os.path.exists(r["source"])
        }
        ignore = lane_ignore(config)
        residue = sorted(
            p
            for paths in crawl_media(lane_dir).values()
            for p in paths
            if os.path.realpath(p) not in seen
            and not is_ignored(os.path.abspath(p), ignore)
        )
        crashed_count = 0
        for p in residue:
            out1 = run_mnamer_test(mnamer, config, p)
            recs1, _t1 = parse_mnamer_output(out1 or "")
            if out1 is not None and not mnamer_crashed(out1) and recs1:
                fill_sources(recs1, lane_dir)
                safe_recs += recs1
            else:
                reason = (
                    "mnamer timed out on this file"
                    if out1 is None
                    else "mnamer crashed parsing this file"
                )
                safe_recs.append(_crash_record(p, reason))
                crashed_count += 1
        if crashed_count:
            eprint(f"   note: mnamer could not parse {crashed_count} file(s)")

    # Defensive: a record without a verdict must never disappear from the
    # overview (mnamer can print a file block and then die).
    for r in safe_recs:
        if r["status"] is None:
            r["status"] = "unmatched"
            r["reason"] = r["reason"] or "no verdict from mnamer"

    # Subtitle rows that belong to a video move as its sidecars. Keeping
    # them as rows makes the subtitle compete with its own video (duplicate
    # episode demotion, double move plan -> false "target exists").
    owned = {
        sc
        for r in safe_recs
        if r.get("source")
        and os.path.splitext(r["source"])[1].lstrip(".").lower() in media_doer.VIDEO_MASK
        for sc in media_doer.find_sidecars(r["source"])
    }
    safe_recs = [r for r in safe_recs if r.get("source") not in owned]

    reuse_existing_series_dirs(safe_recs, config)

    # mnamer numbers a multi-episode file by its FIRST episode (S01E01E02
    # imports as E01), silently losing episodes. Demote them before the
    # confirm prompt so they go to manual handling instead of a wrong move.
    for r in safe_recs:
        if (
            r["status"] == "matched"
            and r.get("source")
            and media_doer.is_multi_episode(r["source"])
        ):
            r["status"] = "unmatched"
            r["reason"] = "multi-episode file — manual handling"

    _demote_duplicate_episodes(safe_recs)

    # Duplicate destinations in this batch: first stays matched, rest become collision.
    seen_dests = set()
    for r in safe_recs:
        if r["status"] == "matched" and r.get("destination"):
            dst = r["destination"]
            if dst in seen_dests:
                r["status"] = "collision"
                r["reason"] = "duplicate destination in this batch"
            else:
                seen_dests.add(dst)

    return safe_recs


_ROW_SEL_RE = re.compile(r"^(-?)(\d+(?:-\d+)?)(?:\s*,\s*\d+(?:-\d+)?)*$")


def parse_selection(ans, n):
    """Parse confirm prompt answer for n confirmed rows.

    Returns ("all", None) | ("indices", set[int]) | ("skip", None) |
    ("decline", None) | ("error", str).
    """
    if ans is None or ans in ("", "n"):
        return ("decline", None)
    # "c" (confirm) is an unadvertised alias since it left the prompt.
    if ans in ("y", "c"):
        return ("all", None)
    if ans == "s":
        return ("skip", None)
    s = ans.strip()
    m = _ROW_SEL_RE.match(s)
    if not m:
        return ("error", "invalid selection — use y, s, N, or row numbers like 1,2-4 or -3")
    exclude = m.group(1) == "-"
    body = s[1:] if exclude else s
    picked = set()
    for part in body.split(","):
        part = part.strip()
        if "-" in part:
            a_s, b_s = part.split("-", 1)
            a, b = int(a_s), int(b_s)
            if a < 1 or a > n:
                return ("error", f"no confirmed row number {a}")
            if b < 1 or b > n:
                return ("error", f"no confirmed row number {b}")
            if a > b:
                return ("error", f"invalid range {a}-{b}")
            picked.update(range(a, b + 1))
        else:
            x = int(part)
            if x < 1 or x > n:
                return ("error", f"no confirmed row number {x}")
            picked.add(x)
    if exclude:
        return ("indices", set(range(1, n + 1)) - picked)
    return ("indices", picked)


def show_overview(rows, config, ui, no_prompt):
    """Render overview box. Returns (confirmed, unmatched, selection_or_None)."""
    roots = library_roots(config)
    confirmed = [r for r in rows if r["status"] == "matched"]
    collision = [r for r in rows if r["status"] == "collision"]
    skipped = [r for r in rows if r["status"] == "skipped"]
    unmatched = [r for r in rows if r["status"] == "unmatched"]

    box = Box(ui, "OVERVIEW", count=len(rows))
    if confirmed:
        box.section("confirmed", ui.green, f"CONFIRMED ({len(confirmed)}) — provider match")
        for i, r in enumerate(confirmed, 1):
            rel = lib_rel(r["destination"], roots) if r.get("destination") else ""
            # Two lines: Box.flush cuts long rows in the middle, which hid
            # the start of the destination behind a long source name.
            box.row(f"{i}) {r['basename']}", last=(i == len(confirmed)))
            box.sub(rel)
    if collision:
        box.section("collision", ui.red, f"COLLISION ({len(collision)}) — destination exists, kept as-is")
        for i, r in enumerate(collision):
            # The reason gets its own line: next to a long scene name the
            # box cuts the middle, and that is where the sizes sit.
            box.row(r["basename"], last=(i == len(collision) - 1))
            box.sub(r["reason"] or "")
    if skipped:
        box.section("nomatch", ui.dim, f"SKIPPED ({len(skipped)})")
        for i, r in enumerate(skipped):
            why = f" ({r['reason']})" if r.get("reason") else ""
            box.row(f"{r['basename']}{why}", last=(i == len(skipped) - 1))
    if unmatched:
        box.blank()
        box.plain(f"{len(unmatched)} file(s) need a pick (no provider hit)", ui.amber)

    box.flush()

    if no_prompt:
        box.close()
        print(
            ui.dim(
                ui.clean(
                    f"would import: {len(confirmed)} confirmed — need a pick: {len(unmatched)}"
                )
            )
        )
        return confirmed, unmatched, None

    if confirmed:
        while True:
            ans = box.ask(
                f"import these {len(confirmed)} confirmed files? [y / s / N / <rows>]",
                short=f"import {len(confirmed)} confirmed? [y/s/N/rows]",
            )
            kind, val = parse_selection(ans, len(confirmed))
            if kind == "error":
                print(ui.amber(val))
                continue
            return confirmed, unmatched, (kind, val)

    box.close()
    return confirmed, unmatched, None


def move_confirmed(confirmed, lane_dir, ui, ignore_patterns=()):
    """Move confirmed rows to the destinations shown in the overview.

    mnamer is only used to find matches: re-running it for the move could
    pick a different match than the one the user confirmed. The move goes
    through media_doer.execute_moves, the same path doer uses.
    """
    groups = []
    failed = 0
    for r in confirmed:
        src = r["source"]
        dst = r.get("destination")
        if not dst:
            failed += 1
            print(ui.red(ui.clean(f"  {ui.g['fail']} not moved: {r['basename']} (no destination)")))
            continue
        group = [(src, dst)]
        if os.path.splitext(src)[1].lstrip(".").lower() in media_doer.VIDEO_MASK:
            for sc in media_doer.find_sidecars(src):
                group.append((sc, media_doer.sidecar_destination(src, dst, sc)))
        groups.append(group)

    moved, moved_sidecars, move_failed = media_doer.execute_moves(groups, ui)
    failed += move_failed

    left = count_left(lane_dir, ignore_patterns)
    sc_part = f" (+{moved_sidecars} sidecar(s))" if moved_sidecars else ""
    print(
        ui.green(f"  {ui.g['ok']} imported: {moved}{sc_part}")
        + ui.dim(ui.clean(f" — left in lane: {left}"))
    )
    return moved, failed


def split_pickable(rows):
    """Split unmatched/crashed rows into (groups, manual).

    groups: list of {"key": str, "name": str, "files": [path, ...]}
    manual: list of (path, reason)
    Sidecar subtitles of a pickable video are skipped silently because
    media_doer moves them alongside their video.
    """
    groups = []
    by_key = {}
    manual = []
    non_videos = []
    pickable_videos = []
    wants = []  # src in row order; resolved below
    resolved = {}  # src -> (prefix, reason)
    candidates = []  # (src, stem)

    def add_group(prefix, src):
        pickable_videos.append(src)
        key = re.sub(r"[\s._-]+", " ", prefix).strip().lower()
        if key not in by_key:
            grp = {"key": key, "name": prefix, "files": []}
            by_key[key] = grp
            groups.append(grp)
        by_key[key]["files"].append(src)

    for r in rows:
        src = r["source"]
        ext = os.path.splitext(src)[1].lstrip(".").lower()
        if ext not in media_doer.VIDEO_MASK:
            non_videos.append(src)
            continue
        if media_doer.is_multi_episode(src):
            manual.append((src, "multi-episode file — manual handling"))
            continue
        if r.get("media") == "Movie" and _YEAR_IN_NAME.search(os.path.basename(src)):
            manual.append((src, "movie with a year in the name — manual handling"))
            continue
        se = media_doer.parse_sxxexx(src)
        if se:
            stem = os.path.splitext(os.path.basename(src))[0]
            prefix = stem[: se[2]].rstrip(" ._-")
            resolved[src] = (
                prefix,
                None if prefix else "no series prefix — manual handling",
            )
            wants.append(src)
            continue
        num, reason = media_doer.parse_own_number(src)
        if num is None:
            manual.append((src, reason))
            continue
        stem = os.path.splitext(os.path.basename(src))[0]
        # episode_stem drops tags after an episode number but masks them
        # otherwise, so "The.English.05" groups as "The.English", not "The".
        # The prefix is cut from the original stem at the match position.
        matches, _template = media_doer.number_layout(media_doer.episode_stem(stem))
        if not matches:
            manual.append((src, reason or "no episode number in the name"))
            continue
        candidates.append((src, stem))
        wants.append(src)

    # The same slot picker the doer numbers by: the group the user picks a
    # show for is exactly the one the doer then handles.
    slots = media_doer.episode_slots([src for src, _stem in candidates])
    for src, stem in candidates:
        matches, slot = slots[src]
        if slot is None:
            resolved[src] = (None, "ambiguous numbering in the file name")
            continue
        prefix = stem[: matches[slot].start()].rstrip(" ._-")
        resolved[src] = (
            prefix,
            None if prefix else "no series prefix — manual handling",
        )

    for src in wants:
        prefix, reason = resolved[src]
        if prefix:
            add_group(prefix, src)
        else:
            manual.append((src, reason))

    sidecars_of_pickable = {
        sc for video in pickable_videos for sc in media_doer.find_sidecars(video)
    }
    for src in non_videos:
        if src in sidecars_of_pickable:
            continue
        manual.append((src, "non-video / subtitle — manual handling"))
    return groups, manual


def _picks_path():
    base = os.environ.get("XDG_STATE_HOME") or os.path.join(
        os.path.expanduser("~"), ".local", "state"
    )
    return os.path.join(base, "mnamer-tools", "picks.json")


def load_picks():
    """series key -> remembered pick {"id": int, "name": str}.

    Tolerant of a missing file and of entries written before the name was
    stored (a bare id).
    """
    try:
        with open(_picks_path(), encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        return {}
    picks = {}
    for key, value in data.items():
        try:
            picks[str(key)] = (
                {"id": int(value["id"]), "name": str(value.get("name") or "")}
                if isinstance(value, dict)
                else {"id": int(value), "name": ""}
            )
        except (TypeError, ValueError, KeyError):
            continue
    return picks


def save_picks(picks):
    path = _picks_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(picks, fh, indent=2, sort_keys=True)
        os.replace(tmp, path)
    except OSError:
        pass


def search_query(name):
    """Search text for a file-name prefix: dots and underscores as spaces."""
    return re.sub(r"[\s._-]+", " ", name).strip()


def search_suggestions(name, limit=3):
    """Spaced form first ("Peep Show" searches better than "Peep.Show"),
    raw name fills the rest; de-duplicated by id."""
    out, seen = [], set()
    for query in dict.fromkeys((search_query(name), name)):
        for s in media_provider.search_show(query, limit=limit):
            if s["id"] not in seen:
                seen.add(s["id"])
                out.append(s)
        if len(out) >= limit:
            break
    return out[:limit]


def picker(groups, dest_root, episode_format, replace_after, ui):
    """Interactive 3-suggestion TVMaze picker per leftover series group."""
    worst_rc = 0
    total = len(groups)
    picks = load_picks()
    for idx, grp in enumerate(groups, 1):
        name = grp["name"]
        files = grp["files"]
        remembered = picks.get(grp["key"])
        card = Box(ui, f'PICK {idx}/{total} · series "{name}" · {len(files)} files')
        for f in files[:10]:
            card.plain(os.path.basename(f))
        if len(files) > 10:
            card.plain(f"… {len(files) - 10} more", ui.dim)
        card.blank()

        sugg = []
        try:
            sugg = search_suggestions(name, limit=3)
        except media_provider.ProviderError:
            card.plain("TVMaze unreachable — i = type an id, Enter = leave", ui.amber)
        else:
            if sugg:
                for i, s in enumerate(sugg, 1):
                    yr = f" ({s['year']})" if s.get("year") else ""
                    card.plain(f"{i}) {s['name']}{yr} [{s['id']}]")
            else:
                card.plain("no TVMaze suggestions", ui.dim)
        if remembered:
            label = remembered["name"] or f"show {remembered['id']}"
            card.plain(f"remembered pick: {label} [{remembered['id']}] (Enter uses it)", ui.dim)

        card.flush()
        show_id = None
        quit_all = False
        enter = "remembered" if remembered else "leave"
        leave = " / n" if remembered else ""
        while True:
            if sugg:
                ans = card.ask(
                    f'pick for "{name}" [1-{len(sugg)} / i{leave} / Enter={enter} / q]',
                    short=f"pick [1-3/i{leave}/Enter/{enter[0]}/q]",
                )
            else:
                ans = card.ask(
                    f'id for "{name}" [i{leave} / Enter={enter} / q]',
                    short=f"id [i{leave}/Enter/{enter[0]}/q]",
                )

            if ans is None or ans == "n":
                break
            if ans == "":
                show_id = remembered["id"] if remembered else None
                break
            if ans == "q":
                quit_all = True
                break
            if ans == "i":
                typed = card.ask("TVMaze id: ")
                if typed is None or typed == "":
                    break
                if typed.isdigit():
                    show_id = int(typed)
                    break
                print(ui.amber("not a valid pick — again, or Enter to leave"))
                continue
            if ans.isdigit() and 1 <= int(ans) <= len(sugg):
                show_id = sugg[int(ans) - 1]["id"]
                break
            print(ui.amber("not a valid pick — again, or Enter to leave"))

        if quit_all:
            break
        if not show_id:
            continue

        rc = media_doer.run_doer(
            show_id, files, dest_root, episode_format, replace_after, ui
        )
        if rc == 1:
            worst_rc = 1
        # Only remember a pick that actually moved at least one file: a
        # declined or failed run must not become the Enter default next
        # time, while a partly imported series (some seasons answered n)
        # still keeps its pick.
        if rc == 0 and not all(os.path.exists(f) for f in files):
            show_name = next((s["name"] for s in sugg if s["id"] == str(show_id)), "")
            if not show_name:
                try:
                    show_name = (media_provider.get_show(show_id) or {}).get("name") or ""
                except media_provider.ProviderError:
                    show_name = ""
            picks[grp["key"]] = {"id": int(show_id), "name": show_name}
            save_picks(picks)

    return worst_rc


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="mnamer-tools",
        description="Overview, confirmed import, and series picker for mnamer lanes.",
    )
    p.add_argument("--mnamer", required=True, help="Path to mnamer executable")
    p.add_argument("--lane-dir", required=True, help="Lane directory to scan")
    p.add_argument("--config", required=True, help="Path to mnamer JSON config")
    p.add_argument("--shows-dir", required=True, help="Shows library destination root")
    p.add_argument("--episode-format", required=True, help="Episode path/filename format")
    p.add_argument("--replace-after", required=True, help="JSON object of post-format replacements")
    p.add_argument("--no-prompt", action="store_true", help="Print overview only; move nothing")
    p.add_argument("--ascii", action="store_true", help="Pure-ASCII glyphs")
    args = p.parse_args(argv)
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

    if not os.path.isdir(args.lane_dir):
        print(ui.dim("lane directory does not exist — nothing to do"))
        return 0

    rows = scan_lane(args.mnamer, args.lane_dir, args.config)
    if rows is None:
        return 1
    if not rows:
        return 0

    confirmed, unmatched, sel = show_overview(rows, args.config, ui, args.no_prompt)
    if args.no_prompt:
        return 0

    ignore = lane_ignore(args.config)
    failed = 0
    if confirmed:
        kind, val = sel
        if kind == "decline":
            print(ui.dim(ui.clean("declined — nothing was changed")))
            return 3
        if kind == "skip":
            print(ui.dim(ui.clean("skipped the confirmed import")))
            selected = []
        elif kind == "all":
            selected = confirmed
        else:
            selected = []
            for i, r in enumerate(confirmed, 1):
                if i in val:
                    selected.append(r)
                else:
                    r["status"] = "unmatched"
                    r["reason"] = "not selected at confirm"
                    unmatched.append(r)
        if selected:
            _moved, failed = move_confirmed(selected, args.lane_dir, ui, ignore)

    picker_rc = 0
    if unmatched:
        groups, manual = split_pickable(unmatched)
        if groups:
            picker_rc = picker(
                groups,
                args.shows_dir,
                args.episode_format,
                args.replace_after_map,
                ui,
            )
        if manual:
            print(ui.dim("left for manual handling:"))
            for path, reason in manual:
                print(ui.dim(ui.clean(f"  {os.path.basename(path)} ({reason})")))
        print(ui.dim(ui.clean(f"left in lane: {count_left(args.lane_dir, ignore)}")))

    if failed or picker_rc == 1:
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
