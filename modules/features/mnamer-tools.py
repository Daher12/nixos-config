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
import signal
import subprocess
import sys

import media_doer
import media_provider
from mnamer_ui import Box, UI

MASK = {"mkv", "mp4", "m4v", "avi", "ts", "wmv", "srt", "ass", "ssa", "sub", "idx"}
_FIRST_NUM = re.compile(r"(?:^|[\s._-])\d{1,3}(?:[\s._-]|$)")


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


def count_mask(dirp):
    """Media-mask file count (same mask mnamer crawls with)."""
    n = 0
    for _root, _dirs, files in os.walk(dirp):
        n += sum(1 for f in files if f.rsplit(".", 1)[-1].lower() in MASK)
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


def _first_num_prefix(stem):
    """Stem prefix before its first standalone number, or None."""
    m = _FIRST_NUM.search(stem)
    if not m or not stem[: m.start()].strip(" ._-"):
        return None
    return stem[: m.start()].rstrip(" ._-")


def parse_mnamer_output(text, require_source_exists=True):
    """Parse `--test --batch --verbose --no-style` output into records.

    F4: a `moving to` line following `no matches found` or `network error`
    inside one record is a guess (no_guess=false), not a provider match —
    record the destination but keep status = "unmatched".

    require_source_exists=False is for parsing a REAL move run, where the
    source paths printed by mnamer are already gone by the time we parse.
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
        if (
            cur["source"] is None
            and line.startswith("/")
            and (not require_source_exists or os.path.exists(line))
        ):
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
    proc = subprocess.run(
        argv,
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        timeout=900,
    )
    if proc.returncode != 0 and not proc.stdout.strip():
        eprint(f"  mnamer exited {proc.returncode}: {proc.stderr.strip()[:300]}")
    return proc.stdout


def mnamer_crashed(text):
    return "CRASH REPORT BEGIN" in text


def _crash_record(path):
    return {
        "basename": os.path.basename(path),
        "size": None,
        "source": path,
        "media": "",
        "status": "unmatched",
        "destination": None,
        "reason": "mnamer crashed parsing this file",
        "crashed": True,
    }


def scan_lane(mnamer, lane_dir, config):
    """Scan lane_dir with mnamer --test. Returns list of rows, or None on format drift."""
    if count_mask(lane_dir) == 0:
        print("no media files in lane")
        return []

    scan_out = run_mnamer_test(mnamer, config, lane_dir)
    crashed_scan = mnamer_crashed(scan_out)
    safe_recs, _total = parse_mnamer_output(scan_out)
    fill_sources(safe_recs, lane_dir)

    if not safe_recs and not crashed_scan and "no media files found" not in scan_out:
        print("mnamer output not recognized — re-verify the parser", file=sys.stderr)
        return None

    if crashed_scan:
        eprint("   note: mnamer crashed on this lane — rescanning file by file")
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
            recs1, _t1 = parse_mnamer_output(out1)
            if recs1:
                fill_sources(recs1, lane_dir)
                safe_recs += recs1
            else:
                safe_recs.append(_crash_record(p))
                crashed_count += 1
        if crashed_count:
            eprint(f"   note: mnamer crashed parsing {crashed_count} file(s)")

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

    Returns ("all", None) | ("indices", set[int]) | ("decline", None) | ("error", str).
    """
    if ans is None or ans in ("", "n"):
        return ("decline", None)
    if ans in ("y", "c"):
        return ("all", None)
    s = ans.strip()
    m = _ROW_SEL_RE.match(s)
    if not m:
        return ("error", "invalid selection — use y, c, N, or row numbers like 1,2-4 or -3")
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
            box.row(
                f"{i}) {r['basename']} → {rel}",
                last=(i == len(confirmed)),
            )
    if collision:
        box.section("collision", ui.red, f"COLLISION ({len(collision)}) — destination exists, kept as-is")
        for i, r in enumerate(collision):
            why = f" ({r['reason']})" if r.get("reason") else ""
            box.row(f"{r['basename']}{why}", last=(i == len(collision) - 1))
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
                f"import these {len(confirmed)} confirmed files? [y / c / N / <rows>]",
                short=f"import {len(confirmed)} confirmed? [y/c/N/rows]",
            )
            kind, val = parse_selection(ans, len(confirmed))
            if kind == "error":
                print(ui.amber(val))
                continue
            return confirmed, unmatched, (kind, val)

    box.close()
    return confirmed, unmatched, None


def move_confirmed(mnamer, config, confirmed, lane_dir, ui):
    """Run mnamer on explicit confirmed sources with real-move safety checks."""
    sources = [r["source"] for r in confirmed]
    preview_by_src = {r["source"]: r.get("destination") for r in confirmed}
    pre_sizes = {}
    for src in sources:
        if os.path.exists(src):
            pre_sizes[src] = os.path.getsize(src)

    # mnamer only moves language-suffixed subtitles; plain sidecars are
    # skipped while the video moves. Track them so they can follow the video.
    sidecar_plans = []
    for r in confirmed:
        src = r["source"]
        if os.path.splitext(src)[1].lstrip(".").lower() in media_doer.VIDEO_MASK:
            for sc in media_doer.find_sidecars(src):
                sidecar_plans.append((src, sc))

    prev_sigint = signal.getsignal(signal.SIGINT)
    try:
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        proc = subprocess.run(
            [mnamer, "--config-path", config, "--no-style", *sources],
            capture_output=True,
            text=True,
            stdin=subprocess.DEVNULL,
        )
    finally:
        signal.signal(signal.SIGINT, prev_sigint)

    if proc.returncode != 0 and proc.stderr.strip():
        eprint(f"   mnamer exited {proc.returncode}: {proc.stderr.strip()[:300]}")

    # The real run can pick a different provider match than the preview.
    # Use the destination mnamer printed for this run when available.
    actual = {}
    try:
        recs, _ = parse_mnamer_output(proc.stdout, require_source_exists=False)
        # Key by full source path: two files with the same basename in
        # different subfolders must not steal each other's destination.
        actual = {
            r["source"]: r["destination"]
            for r in recs
            if r.get("source") and r.get("destination")
        }
    except Exception:
        actual = {}

    moved = 0
    failed = 0
    moved_sources = set()
    for r in confirmed:
        src = r["source"]
        preview = preview_by_src.get(src)
        dst = actual.get(src) or preview
        base = r["basename"]
        if os.path.exists(src):
            failed += 1
            print(ui.red(f"  {ui.g['fail']} not moved: {base} (source still present)"))
        elif dst and os.path.exists(dst):
            if src in pre_sizes and os.path.getsize(dst) != pre_sizes[src]:
                failed += 1
                print(ui.red(f"  {ui.g['fail']} not moved: {base} (size mismatch)"))
            else:
                moved += 1
                moved_sources.add(src)
        else:
            # Source is gone and no destination exists: mnamer may have
            # deleted it or moved it somewhere unparseable. That is a
            # failure, never a successful import.
            failed += 1
            print(
                ui.red(
                    ui.clean(f"  {ui.g['fail']} not moved: {base} (source gone, no destination found)")
                )
            )

    moved_sidecars = 0
    for video_src, sc in sidecar_plans:
        if video_src not in moved_sources or not os.path.exists(sc):
            continue
        video_dst = actual.get(video_src) or preview_by_src.get(video_src)
        if not video_dst or not os.path.exists(video_dst):
            continue
        sc_dst = media_doer.sidecar_destination(video_src, video_dst, sc)
        if os.path.exists(sc_dst):
            failed += 1
            print(
                ui.red(
                    ui.clean(f"  {ui.g['fail']} sidecar not moved: {sc_dst} already exists")
                )
            )
            continue
        try:
            media_doer.move_file(sc, sc_dst)
            moved_sidecars += 1
        except OSError as exc:
            failed += 1
            print(ui.red(ui.clean(f"  {ui.g['fail']} sidecar not moved: {sc}: {exc}")))

    left = count_mask(lane_dir)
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
    Sidecar subtitles sharing a stem with a pickable video are skipped
    silently because media_doer moves them alongside their video.
    """
    groups = []
    by_key = {}
    manual = []
    non_videos = []
    pickable_stems = set()
    for r in rows:
        src = r["source"]
        ext = os.path.splitext(src)[1].lstrip(".").lower()
        if ext not in media_doer.VIDEO_MASK:
            non_videos.append(src)
            continue
        if media_doer.is_multi_episode(src):
            manual.append((src, "multi-episode file — manual handling"))
            continue
        stem = os.path.splitext(os.path.basename(src))[0]
        se = media_doer.parse_sxxexx(src)
        if se:
            prefix = stem[: se[2]].rstrip(" ._-") or None
            why = None
        else:
            num, reason = media_doer.parse_own_number(src)
            prefix = _first_num_prefix(stem) if num is not None else None
            why = reason
        if not prefix:
            manual.append((src, why or "no series prefix — manual handling"))
            continue
        pickable_stems.add(os.path.splitext(src)[0])
        key = re.sub(r"[\s._-]+", " ", prefix).strip().lower()
        if key not in by_key:
            grp = {"key": key, "name": prefix, "files": []}
            by_key[key] = grp
            groups.append(grp)
        by_key[key]["files"].append(src)
    for src in non_videos:
        if os.path.splitext(src)[0] in pickable_stems:
            continue
        manual.append((src, "non-video / subtitle — manual handling"))
    return groups, manual


def picker(groups, dest_root, episode_format, replace_after, ui):
    """Interactive 3-suggestion TVMaze picker per leftover series group."""
    worst_rc = 0
    total = len(groups)
    for idx, grp in enumerate(groups, 1):
        name = grp["name"]
        files = grp["files"]
        card = Box(ui, f'PICK {idx}/{total} · series "{name}" · {len(files)} files')
        for f in files[:10]:
            card.plain(os.path.basename(f))
        if len(files) > 10:
            card.plain(f"… {len(files) - 10} more", ui.dim)
        card.blank()

        sugg = []
        try:
            sugg = media_provider.search_show(name, limit=3)
        except media_provider.ProviderError:
            card.plain("TVMaze unreachable — i = type an id, Enter = leave", ui.amber)
        else:
            if sugg:
                for i, s in enumerate(sugg, 1):
                    yr = f" ({s['year']})" if s.get("year") else ""
                    card.plain(f"{i}) {s['name']}{yr} [{s['id']}]")
            else:
                card.plain("no TVMaze suggestions", ui.dim)

        card.flush()
        show_id = None
        quit_all = False
        while True:
            if sugg:
                ans = card.ask(
                    f'pick for "{name}" [1-{len(sugg)} / i / Enter=leave / q]',
                    short="pick [1-3/i/Enter/q]",
                )
            else:
                ans = card.ask(
                    f'id for "{name}" [i / Enter=leave / q]',
                    short="id [i/Enter/q]",
                )

            if ans is None or ans == "":
                break
            if ans == "q":
                quit_all = True
                break
            if ans == "i":
                typed = card.ask("TVMaze id: ")
                if typed is None or typed == "":
                    break
                if typed.isdigit():
                    show_id = typed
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

    failed = 0
    if confirmed:
        kind, val = sel
        if kind == "decline":
            print(ui.dim(ui.clean("declined — nothing was changed")))
            return 3
        if kind == "all":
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
            _moved, failed = move_confirmed(
                args.mnamer, args.config, selected, args.lane_dir, ui
            )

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
        print(ui.dim(ui.clean(f"left in lane: {count_mask(args.lane_dir)}")))

    if failed or picker_rc == 1:
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
