#!/usr/bin/env python3
# mnamer-review — lane overview table + fix cards + picked/bulk execution.
#
# The whole interactive surface of mnamer-tools (overview / kinder-overview
# / review) is ONE flow: parses mnamer's OWN --test output (so the preview
# is by construction what a real import would do) for the safe config AND
# the guess config, splits the lane into CONFIRMED / SUSPICIOUS / GUESSED /
# UNMATCHED / COLLISION / SKIPPED, then offers ONE framed fix card per file
# that needs a decision: mnamer's match flagged by the wrong-match screen
# (flag_suspicious — no_guess only guards zero-hit files), or a no-hit file
# with its filename guess as the `g` answer. Cards research rename
# suggestions via direct TMDb/TvMaze queries (language=de, ae/ue/oe<->ä/ü/ö,
# und/and, loose variants — the known scene-name failure class) and execute
# PICKED renames through mnamer's --id-* directives. This script NEVER
# moves a file itself: every accepted pick is applied by mnamer, which
# enforces all formatting, destination and no-overwrite rules. Overview
# mode additionally imports the confirmed rows in one bulk run after the
# final y/N; review mode never touches confirmed rows.
#
# All prompts go through readline when the module is available, so arrow
# keys edit the line instead of leaking ^[[A artifacts into the answer.
#
# Output-format coupling: the parser targets mnamer 2.6.0's test-mode
# output (Processing "<file>" ... / moving to <dest> / skipping (...)).
# Re-verify on nixpkgs mnamer bumps (lore 2026-11-22). The suspicion
# screen (flag_suspicious) slices the matched title/year out of the
# formatted destination via the lane config's library roots — that assumes
# the module's default movie/episode format templates; nix-media keeps the
# defaults, custom formats just yield no verdict (rows ride).

import argparse
import difflib
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
import urllib.request

try:
    import readline  # arrow keys + history in interactive prompts
except ImportError:  # nix-media's python3 ships readline; pipes never load it
    readline = None

# mnamer 2.6.0's bundled public API key (providers.py — ships with every
# mnamer install). Read-only search use only; NOT a user secret.
# House rule: never place real user keys in repo files.
TMDB_KEY = "db972a607f2760bb19ff8bb34074b4c7"

# Extension mask, same as features.mnamer's `mask` option (keep in sync).
MASK = {"mkv", "mp4", "m4v", "avi", "ts", "wmv", "srt", "ass", "ssa", "sub", "idx"}

# Scene-tag tokens dropped from filenames before building search queries.
_TAG = re.compile(
    r"^(1080p|720p|2160p|4320p|480p|x264|x265|h264|h265|hevc|avc|xvid|"
    r"bluray|bdrip|dvdrip|web|webrip|webdl|hdtv|microhd|remux|"
    r"dts|ac3|ac3d|ddp|dd|aac|aac2|flac|truehd|atmos|dl|"
    r"german|deutsch|engl|english|complete|pal|repack|proper|internal|"
    r"extended|uncut|subbed|subs|dubbed|hq|ps3|untouched)$",
    re.I,
)
_HASHY = re.compile(r"^[A-Za-z0-9_-]{6,}__")  # "KjMjr5A__" upload prefixes
_YEAR = re.compile(r"(19\d{2}|20\d{2})")
# Episode/season markers and short bare numbers pollute series queries
# ("Feuerwehrmann Sam S01E01" finds nothing on TMDb-tv). 4-digit numbers
# survive (years — and titles like "1917" keep their year fallback).
_EP_MARK = re.compile(
    r"^(s\d{1,3}(e\d{1,3})?|e\d{1,3}|\d{1,3}x\d{1,3}|"
    r"staffel|season|folge|episode|ep|teil)$",
    re.I,
)
_UMLAUTS = [("ä", "ae"), ("ö", "oe"), ("ü", "ue")]  # ß deliberately excluded


def eprint(*a):
    print(*a, file=sys.stderr)


def http_json(url, params=None, headers=None, data=None, timeout=10):
    if params:
        url = url + "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers=headers or {}, data=data)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8", "replace"))


_SGR = re.compile(r"\x1b\[[0-9;]*m")


def ask_prompt(text):
    r"""Make a prompt readline-safe.

    With the readline line editor active, ANSI codes must be wrapped as
    \001..\002 (RL_PROMPT_START/END_IGNORE) or readline miscounts the
    prompt width and redraws garbled. Without readline — or on pipes,
    where CPython never engages it (needs tty stdin+stdout) — the text
    passes through unchanged and harness output stays byte-clean.
    """
    if readline is None or not (sys.stdin.isatty() and sys.stdout.isatty()):
        return text
    return _SGR.sub(lambda m: "\x01" + m.group(0) + "\x02", text)


def _ask(prompt):
    """input() with a readline-safe prompt; None on EOF (pipe or ^D)."""
    try:
        return input(ask_prompt(prompt)).strip().lower()
    except EOFError:
        return None


# ----------------------------------------------------------- presentation
# Boxed-tree renderer (style A, 2026-11-22): framed box, tree rows,
# glyph section headers, ANSI colors on terminals. Colors auto-off when
# piped (isatty) or NO_COLOR is set — harness output stays clean;
# --ascii swaps the whole glyph set for a pure-ASCII fallback.


GLYPHS = {
    "unicode": {
        "tl": "┌", "tr": "┐", "bl": "└", "br": "┘", "h": "─", "v": "│",
        "ml": "├", "mr": "┤",
        "confirmed": "●", "guessed": "◐", "collision": "⚠", "nomatch": "○",
        "ok": "✓", "fail": "✗", "pick": "▌",
        "branch": "├──", "last": "└──", "arrow": "└─▶", "ell": "…",
    },
    "ascii": {
        "tl": "+", "tr": "+", "bl": "+", "br": "+", "h": "-", "v": "|",
        "ml": "+", "mr": "+",
        "confirmed": "*", "guessed": "~", "collision": "!", "nomatch": "o",
        "ok": "+", "fail": "x", "pick": ">",
        "branch": "|-", "last": "\\-", "arrow": "  \\->", "ell": "...",
    },
}

_ANSI = re.compile(r"\x1b\[[0-9;]*m")


def vlen(s):
    """Visible length (ANSI codes don't count)."""
    return len(_ANSI.sub("", s))


class UI:
    def __init__(self, ascii_mode=False):
        self.ascii_mode = ascii_mode
        self.g = GLYPHS["ascii" if ascii_mode else "unicode"]
        self.color = sys.stdout.isatty() and not os.environ.get("NO_COLOR")

    def _c(self, code, s):
        return f"\x1b[{code}m{s}\x1b[0m" if self.color else s

    def green(self, s):
        return self._c("32", s)

    def amber(self, s):
        return self._c("33", s)

    def red(self, s):
        return self._c("31", s)

    def dim(self, s):
        return self._c("2", s)

    def bold(self, s):
        return self._c("1", s)

    def width(self):
        # Not always full-screen: honor the real terminal, clamp to a
        # usable band (narrow terms get tighter truncation, oversized
        # ones a readable cap).
        w = shutil.get_terminal_size((100, 24)).columns
        return max(40, min(w, 110))

    def trunc(self, s, width):
        ell = self.g["ell"]
        if len(s) <= width:
            return s
        if width <= len(ell):
            return ell[:width]
        keep = width - len(ell)  # result is EXACTLY width chars
        half = keep // 2
        return s[:half] + ell + s[len(s) - (keep - half):]

    def clean(self, s):
        """ASCII mode: strip non-ASCII CHROME (data bytes pass through)."""
        if not self.ascii_mode:
            return s
        return (
            s.replace("·", "-").replace("—", "-")
            .replace("←", "<").replace("→", ">")
        )


class Box:
    """Framed overview box; collects items, renders on flush()."""

    def __init__(self, ui, title, count=None):
        self.ui = ui
        self.items = []  # ("text"|"blank"|"sep", text, color_fn)
        self.title = title
        # int = file count (renders " N files "); str = free label
        # (fix cards: the kind) rendered as-is right-aligned.
        self.count = count

    def blank(self):
        self.items.append(("blank", "", None))

    def sep(self):
        self.items.append(("sep", "", None))

    def section(self, glyph_key, color_fn, heading, tag=None):
        self.blank()
        g = self.ui.g[glyph_key]
        text = f"{g} {heading}"
        if tag:
            # Right-aligned card-range tag ("card 1/3"): padded so the tag
            # ends near the border; skipped when the heading is too long
            # to fit both.
            inner = self.ui.width() - 2
            gap = inner - 3 - vlen(text) - vlen(tag)
            if gap >= 1:
                text += " " * gap + tag
        self.items.append(
            ("text", text, lambda s: color_fn(self.ui.bold(s)))
        )

    def plain(self, text, color_fn=None, indent="  "):
        """Glyph-free row (fix-card body); `indent=""` for its lead rows."""
        self.items.append(("text", indent + text, color_fn))

    def row(self, text, color_fn=None, last=False):
        self.items.append(("text", self.ui.g["last" if last else "branch"] + " " + text, color_fn))

    def sub(self, text, color_fn=None):
        self.items.append(("text", "    " + self.ui.g["arrow"] + " " + text, color_fn))

    def _top(self):
        ui, g = self.ui, self.ui.g
        inner = self.ui.width() - 2
        left = " " + ui.clean(self.title) + " "
        if self.count is None:
            right = " "
        elif isinstance(self.count, str):
            right = f" {self.count} "
        else:
            right = f" {self.count} files "
        # -1: the decorative h glyph after the corner is part of the
        # border — without it the top line renders 1 char wider than the
        # frame (pre-existing off-by-one, exposed at narrow widths).
        fill = inner - 1 - vlen(left) - vlen(right)
        if fill < 1:
            left = " " + ui.trunc(self.title, max(inner - 7, 3)) + " "
            fill = inner - 1 - vlen(left) - vlen(right)
            fill = max(fill, 0)
        top = g["tl"] + g["h"] + ui.bold(left) + g["h"] * fill + right + g["tr"]
        print(top)

    def flush(self):
        ui, g = self.ui, self.ui.g
        w = self.ui.width()
        inner = w - 2
        self._top()
        for kind, text, color in self.items:
            if kind == "blank":
                print(g["v"] + " " * inner + g["v"])
                continue
            if kind == "sep":
                print(g["ml"] + g["h"] * inner + g["mr"])
                continue
            t = ui.clean(ui.trunc(text, inner - 3))
            line = g["v"] + " " + (color(t) if color else t)
            print(line + " " * max(w - 1 - vlen(line), 0) + g["v"])

    def ask(self, question, short=None):
        """Footer prompt band: ├──┤ + inline question + └──┘ after answer.

        Narrow terminals: a compact `short` question is preferred when the
        long one wouldn't fit; the [y/c/N] tail is NEVER truncated. The
        prompt goes through input() (with ask_prompt) so the readline
        editor owns the line — arrow keys edit instead of landing in the
        answer as ^[[A artifacts.
        """
        ui, g = self.ui, self.ui.g
        inner = self.ui.width() - 2
        print(g["ml"] + g["h"] * inner + g["mr"])
        prompt = None
        for cand in (question, short):
            if cand is None:
                continue
            cand = ui.clean(cand)
            m = re.match(r"^(.*?)(\[[^\]]*\])\s*$", cand)
            opts = m.group(2) if m else ""
            q = (m.group(1).strip() if m else cand)
            if vlen(q) + len(opts) + 4 <= inner or cand is short:
                if vlen(q) + len(opts) + 4 > inner:
                    q = ui.trunc(q, max(inner - 4 - len(opts), 3)).rstrip()
                prompt = g["v"] + ui.bold(" " + q + " " + opts) + " "
                break
        if prompt is None:
            prompt = g["v"] + ui.bold(" " + ui.trunc(question, inner - 4)) + " "
        try:
            ans = input(ask_prompt(prompt)).strip().lower()
        except EOFError:
            ans = None  # EOF (^D / closed stdin) — caller decides: quit / decline
        if ans is not None and not sys.stdout.isatty():
            print()  # piped: no echoed Enter — end the prompt line ourselves
        print(g["bl"] + g["h"] * inner + g["br"])
        return ans

    def close(self):
        """Close the frame without a prompt (--no-prompt, summaries)."""
        ui, g = self.ui, self.ui.g
        print(g["bl"] + g["h"] * (self.ui.width() - 2) + g["br"])


# ---------------------------------------------------------------- parsing


def crawl_media(dirp):
    """basename -> [absolute paths], the same mask mnamer crawls with."""
    found = {}
    for root, _dirs, files in os.walk(dirp):
        for f in files:
            if f.rsplit(".", 1)[-1].lower() in MASK:
                found.setdefault(f, []).append(os.path.join(root, f))
    return found


def parse_mnamer_output(text):
    """Parse `--test --batch --verbose --no-style` output into records.

    Per-file sequence (mnamer 2.6.0 frontends.py): heading
    `Processing <type> "<file>" (<size>)`, then (verbose) the absolute
    source path, then the verdict: `moving to <dest>` |
    `skipping (--no-guess|--no-overwrite|user request)` |
    `no matches found` | `network error`.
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
        # verbose debug line: the absolute source path (exists on disk)
        if cur["source"] is None and line.startswith("/") and os.path.exists(line):
            cur["source"] = line
            continue
        m = re.match(r"^moving to (.+)$", line)
        if m:
            cur["status"], cur["destination"] = "matched", m.group(1)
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
    # extra: additional value flags appended before the target (used by
    # the import override preview, e.g. ["--id-tvmaze", "84261"]).
    argv = [mnamer, "--config-path", config, "--test", "--batch"]
    if verbose:
        argv.append("--verbose")
    argv += ["--no-style"]
    if extra:
        argv += extra
    argv += [target]
    proc = subprocess.run(argv, capture_output=True, text=True, timeout=900)
    if proc.returncode != 0 and not proc.stdout.strip():
        eprint(f"  mnamer exited {proc.returncode}: {proc.stderr.strip()[:300]}")
    return proc.stdout


# ------------------------------------------------------------ suggestions


def parse_title_tokens(name):
    """Scene-name normalization core: returns (keep, year, stem, loose).

    Shared by suspicious_queries (provider search), flag_suspicious
    (wrong-match heuristic) and the fix cards' candidate research.
    keep is the residual title BEFORE the "or raw stem" fallback — empty
    means nothing parseable survived (numeric titles like "12 12 12":
    their digit tokens die in the bare-number/episode/tag strips). stem
    is the extension- and hash-prefix-stripped name, the fallback
    suspicious_queries searches with. loose re-runs the strips WITHOUT the
    bare 1-3-digit filter (episode markers, tags, group suffix and the
    trailing year still removed) and so recovers numeric-only titles
    ("12.12.12.S01E01.1080p" -> "12 12 12"); ordinary titles collapse to
    the same string as keep.
    """
    name = os.path.splitext(name)[0]
    name = _HASHY.sub("", name)
    # Scene names put the release year last (1917.2019, Blade.Runner.2049.…2017)
    # — the trailing year-like token is the year, earlier ones are title.
    years = _YEAR.findall(name)
    year = years[-1] if years else None
    tokens = [t for t in re.split(r"[.\s_\-\[\]()]+", name) if t]
    # Scene group suffix: a final token right after a tag token
    # ("…BluRay.x265-FuN" -> FuN) is the release group, not the title.
    if len(tokens) >= 2 and _TAG.match(tokens[-2]) and not _TAG.match(tokens[-1]):
        tokens = tokens[:-1]
    # Episode markers and bare 1-3 digit numbers (season/part numbers).
    ep_free = [t for t in tokens if not _EP_MARK.match(t)]
    if ep_free:
        tokens = ep_free

    def strip(tok):
        out = [t for t in tok if not _TAG.match(t)]
        if year and year in out:
            out = [t for t in out if t != year] or out  # "1917" keeps its title
        return out

    loose = strip(tokens)
    tokens = [t for t in tokens if not re.match(r"^\d{1,3}$", t)] or tokens
    keep = strip(tokens)
    return keep, year, name, loose


def score(query_title, query_year, cand):
    r = difflib.SequenceMatcher(
        None, query_title.lower(), (cand["title"] or "").lower()
    ).ratio()
    if query_year and cand["year"] and query_year == cand["year"]:
        r = min(1.0, r + 0.15)
    return r


# Similarity floor for flagging a matched row: the wrong-match class
# measures ~0.0-0.1 ("12 12 12" -> "Becoming"), legitimate provider
# alias matches ride >= ~0.4 ("Bob der Baumeister" -> "Bob the Builder").
_SUSPECT_RATIO = 0.35

# Providers accepted by the <row>:<id> override answer (mnamer --id-*).
PROVIDERS = ("tmdb", "tvdb", "tvmaze")


def library_roots(config_path):
    """(movie_root, episode_root) from the lane's generated mnamer config.

    Used to slice the matched title out of the formatted destination (the
    only match metadata mnamer's test output carries). Reading the roots
    from the lane's own config keeps the slice per-lane correct (kinder
    has its own roots) without threading format templates through --lane.
    """
    try:
        with open(config_path, encoding="utf-8") as fh:
            cfg = json.load(fh)
        return cfg.get("movie_directory"), cfg.get("episode_directory")
    except Exception:
        return None, None


def matched_title(rec, roots):
    """(title, year|None) sliced from the destination, or (None, None).

    Destination layout under the module's default formats: movies
    "<root>/<Title> (<year>)/…", series "<root>/<Series>/Season …/…".
    Anything else (custom format, destination outside both roots) yields
    no verdict — heuristics skip that row instead of guessing.
    """
    dest = rec.get("destination")
    if not dest or not roots:
        return None, None
    series = "movie" not in (rec.get("media") or "").lower()
    preferred, other = (roots[1], roots[0]) if series else (roots[0], roots[1])
    base = None
    for root in (preferred, other):
        if root:
            root = root.rstrip("/")
            if dest.startswith(root + "/"):
                base = dest[len(root) + 1:].split("/")[0]
                break
    if not base or base in (".", ".."):
        return None, None
    m = re.search(r"\s*\((\d{4})\)$", base)
    if m:
        return base[: m.start()].strip(), m.group(1)
    return base, None


def lib_rel(path, roots):
    """Path relative to whichever library root contains it (display)."""
    for root in roots or ():
        if root:
            root = root.rstrip("/")
            if path.startswith(root + "/"):
                return path[len(root) + 1:]
    return path


def flag_suspicious(rec, roots):
    """Reasons to distrust an already-matched record; empty list = trust.

    no_guess only guards ZERO-hit files — a wrong metadata hit sails
    through as "matched" and re-derails identically every run ("12 12 12"
    -> "Becoming"). Hold flags, all cheap (no provider traffic):
    - numeric/unparsable title: no alphabetic token survived scene
      normalization (or none at all) AND the match is alphabetic or
      unverifiable — a numeric match ("1917" -> "1917", "12 12 12" ->
      "12 12 12") is a perfect hit and rides;
    - low similarity: parsed title vs matched title (year-bonus score),
      best of the cleaned title and the separator-normalized stem, below
      _SUSPECT_RATIO — the cleaned title collapses for numeric filenames,
      the raw stem rescues them;
    - year mismatch: filename year vs destination year (movies).
    """
    reasons = []
    keep, fyear, stem, _loose = parse_title_tokens(rec["basename"])
    title = " ".join(keep).strip() or stem
    mtitle, myear = matched_title(rec, roots)
    numeric_parsed = (not keep) or (
        not any(re.search(r"[^\d\s]", t) for t in keep)
    )
    if numeric_parsed and (mtitle is None or re.search(r"[A-Za-z]", mtitle)):
        reasons.append(
            "numeric/unparsable title" if not keep else "numeric-only title"
        )
    if mtitle is not None:
        norm_stem = re.sub(r"[.\s_\-\[\]()]+", " ", stem).strip().lower()
        r = max(
            score(title, fyear, {"title": mtitle, "year": myear}),
            score(norm_stem, fyear, {"title": mtitle, "year": myear}),
        )
        if r < _SUSPECT_RATIO:
            reasons.append(f"parsed '{title}' vs matched '{mtitle}' ({r:.0%})")
        if fyear and myear and fyear != myear:
            reasons.append(f"year {fyear} vs matched {myear}")
    return reasons


def _tmdb_tv(q):
    """Series search via TMDb TV (language=de — German titles, alive).

    TVDb's v3 /search/series is gone (404, probed 2026-11-22) and v4
    rejects mnamer's bundled key — TMDb-tv is the only German series
    search left. Candidates carry the TMDb tv id; the exec step resolves
    it to the lane provider's id (resolve_series_ids)."""
    r = http_json(
        "https://api.themoviedb.org/3/search/tv",
        params={"api_key": TMDB_KEY, "query": q, "language": "de"},
    )
    return [
        {
            "provider": "tmdb-tv",
            "id": i["id"],
            "title": i.get("name") or i.get("original_name"),
            "year": (i.get("first_air_date") or "")[:4],
        }
        for i in r.get("results", [])[:5]
    ]


def _tvmaze_tv(q):
    """Series search via TvMaze (keyless) — the picker's second opinion.

    TMDb-tv is the primary series search (German, language=de) but the
    catalogs disagree on numeric/short titles: "12 12 12" hits on TvMaze
    with the correct show while TMDb-tv is unreliable there. Candidates
    carry BOTH the tvmaze id and the TVDb id, so a pick needs no
    resolution chain (exec goes straight to --id-tvmaze / --id-tvdb)."""
    r = http_json(
        "https://api.tvmaze.com/search/shows",
        params={"q": q},
    )
    return [
        {
            "provider": "tvmaze",
            "id": i["show"]["id"],
            "title": i["show"].get("name"),
            "year": (i["show"].get("premiered") or "")[:4],
            "tvdb": (i["show"].get("externals") or {}).get("thetvdb"),
        }
        for i in r[:5]
    ]


def resolve_series_ids(cand, episode_api):
    """TMDb tv id -> (directive flag, provider id) for mnamer's --id-*.

    TMDb external_ids yields the TVDb id; tvmaze lanes need one further
    lookup (tvmaze's tvdb-keyed lookup). Raises on any missing link.
    """
    ext = http_json(
        "https://api.themoviedb.org/3/tv/" + str(cand["id"]) + "/external_ids",
        params={"api_key": TMDB_KEY},
    )
    tvdb_id = ext.get("tvdb_id")
    if not tvdb_id:
        raise RuntimeError(f"no tvdb id for tmdb tv {cand['id']}")
    if episode_api == "tvdb":
        return "--id-tvdb", tvdb_id
    show = http_json(
        "https://api.tvmaze.com/lookup/shows",
        params={"thetvdb": tvdb_id},
    )
    if isinstance(show, list):
        show = show[0] if show else None
    if not show or not show.get("id"):
        raise RuntimeError(f"tvmaze has no show for tvdb {tvdb_id}")
    return "--id-tvmaze", show["id"]


def _tmdb(q, year):
    params = {"api_key": TMDB_KEY, "query": q, "language": "de"}
    if year:
        params["year"] = year
    r = http_json("https://api.themoviedb.org/3/search/movie", params=params)
    return [
        {
            "provider": "tmdb",
            "id": i["id"],
            "title": i.get("title") or i.get("original_title"),
            "year": (i.get("release_date") or "")[:4],
        }
        for i in r.get("results", [])[:5]
    ]


def search_candidates(query, kind, episode_api, tvmaze_fallback=False):
    """Candidate dicts best-effort; ([...], provider_failed).

    tvmaze_fallback (picker only): for series, a keyless TvMaze second
    opinion runs when no TMDb-tv candidate scores >= 0.6 — the catalogs
    disagree on numeric/short titles ("12 12 12" hits on TvMaze, TMDb-tv
    is unreliable there). Same-title hits from both catalogs merge, so
    the user sees one row per show, not one per provider."""
    out, failed = [], False
    for q in query[2]:
        try:
            if kind == "movie":
                # Year-filtered first; a year-less retry tier follows when
                # the filename's year filtered everything away.
                out += _tmdb(q, query[1])
            else:  # series — TMDb-tv, German + alive (see _tmdb_tv)
                out += _tmdb_tv(q)
        except Exception:
            failed = True
    if kind == "movie" and query[1] and not out:
        for q in query[2]:
            try:
                out += _tmdb(q, None)
            except Exception:
                failed = True
    if kind == "movie" and not out and query[2]:
        # Heavy pollution fallback: progressively shorter prefixes (the
        # year param keeps precision) — "Ponyo Das große …" style titles
        # survive even when tag-stripping can't clean the query.
        words = query[2][0].split()
        for n in (2, 1):
            if len(words) > n:
                try:
                    out += _tmdb(" ".join(words[:n]), query[1])
                except Exception:
                    failed = True
                if out:
                    break
    if kind == "series" and tvmaze_fallback:
        # Candidates carry no "score" yet (assigned in the dedupe loop
        # below) — score them here with the same function.
        best_so_far = max(
            (score(query[0], query[1], c) for c in out), default=0.0
        )
        if best_so_far < 0.6:
            for q in query[2][:2]:
                try:
                    out += _tvmaze_tv(q)
                except Exception:
                    failed = True
    best = {}
    for c in out:
        c["score"] = score(query[0], query[1], c)
        key = (c["provider"], c["id"])
        if key not in best or c["score"] > best[key]["score"]:
            best[key] = c
    # Cross-provider merge: identical (title, year) from two catalogs is
    # one show — keep the higher-scoring row.
    merged = {}
    for c in best.values():
        key = ((c["title"] or "").lower(), c["year"])
        if key not in merged or c["score"] > merged[key]["score"]:
            merged[key] = c
    top = sorted(merged.values(), key=lambda c: -c["score"])[:3]
    return top, failed


def fmt_cand(i, c):
    return (
        f"    {i}) {c['title']} ({c['year'] or '?'})  "
        f"[{c['provider']} {c['id']}]  {c['score']:.0%}"
    )


def suspicious_queries(basename):
    """(best_title, year, [queries]) for the picker's research.

    Numeric filenames lose their digits in the cleaned title
    ("12.12.12.S01E01" keeps only the garbage stem), so the LOOSE variant
    leads when it differs — that is exactly the query class mnamer's own
    batch pick derails on ("12 12 12" -> "Becoming"/"Firefly Lane"). The
    best_title travels back as the scoring reference so the right answer
    shows ~100%, not a stem-vs-title mismatch."""
    keep, year, stem, loose = parse_title_tokens(basename)
    title = " ".join(keep).strip() or stem
    loose_title = " ".join(loose).strip() or stem
    best = loose_title if loose_title.lower() != title.lower() else title
    queries = [best]
    ascii_from_umlaut = best
    for um, asc in _UMLAUTS:
        ascii_from_umlaut = ascii_from_umlaut.replace(um, asc)
    queries.append(ascii_from_umlaut)  # Dornröschen -> Dornroeschen
    umlaut_from_ascii = ascii_from_umlaut
    for um, asc in _UMLAUTS:
        umlaut_from_ascii = umlaut_from_ascii.replace(asc, um)
    queries.append(umlaut_from_ascii)  # Dornroeschen -> Dornröschen
    for v in list(queries):
        if " und " in v:
            queries.append(v.replace(" und ", " and "))
        if " and " in v:
            queries.append(v.replace(" and ", " und "))
    seen, out = set(), []
    for q in queries:
        q = q.strip()
        if q and q.lower() not in seen:
            seen.add(q.lower())
            out.append(q)
    return best, year, out[:4]


def pick_directive(cand, lane):
    """(directive flag, provider id) for a picked candidate.

    tvmaze candidates carry their own id AND the TVDb id (no resolution
    chain), tmdb movies go straight to --id-tmdb, tmdb-tv series resolve
    through resolve_series_ids like review-mode picks always have.
    Resolving at PICK time keeps the previewed move and the executed one
    identical."""
    if cand["provider"] == "tvmaze":
        if lane["episode_api"] == "tvdb" and cand.get("tvdb"):
            return "--id-tvdb", cand["tvdb"]
        return "--id-tvmaze", cand["id"]
    if cand["provider"] == "tmdb":
        return "--id-tmdb", cand["id"]
    return resolve_series_ids(cand, lane["episode_api"])


def parse_manual_id(text, kind, episode_api):
    """(directive, id) from a typed id, or (None, hint).

    Accepts "<id>" and "<provider>-<id>" (tmdb|tvdb|tvmaze). A bare id
    defaults to the lane's episode provider on series rows and tmdb on
    movie rows. Cross-kind combos are rejected with a hint (mnamer's
    --id-tmdb is movie-side; --id-tvdb/--id-tvmaze are episode-side)."""
    text = (text or "").strip().lower()
    if not text:
        return None, "empty id"
    prov, ident = None, text
    if "-" in text:
        p, i2 = text.split("-", 1)
        if p in PROVIDERS:
            prov, ident = p, i2
    if prov is None:
        prov = episode_api if kind == "series" else "tmdb"
    if kind == "series" and prov == "tmdb":
        return None, "shows need tvdb-<id> or tvmaze-<id> (no --id-tmdb for series)"
    if kind == "movie" and prov != "tmdb":
        return None, "movies need tmdb-<id>"
    if not ident.isdigit():
        return None, "ids are numeric (e.g. 84261 or tvdb-450094)"
    return "--id-" + prov, ident


def preview_directive(mnamer, config, source, directive):
    """Destination a forced id would produce (--test + the directive on
    this ONE file), or None when it matches nothing. The id+test combo is
    live-verified against mnamer 2.6.0 (2026-11-27)."""
    flag, ident = directive
    recs, _ = parse_mnamer_output(
        run_mnamer_test(
            mnamer, config, source, verbose=False, extra=[flag, str(ident)]
        )
    )
    return next((r["destination"] for r in recs if r["destination"]), None)


# ------------------------------------------------------------------ lanes


def count_mask(dirp):
    """Media-mask file count (same mask mnamer crawls with)."""
    n = 0
    for _root, _dirs, files in os.walk(dirp):
        n += sum(1 for f in files if f.rsplit(".", 1)[-1].lower() in MASK)
    return n


# ------------------------------------------------------- fix cards + flow


def fix_card(lane, mnamer, ui, kind, r, idx, total, guess=None, can_keep=True):
    """One framed FIX card for a row that needs a decision.

    kind "suspicious": mnamer's match was flagged (flag_suspicious) — the
    card shows the match, the flag reasons and researched top-3 candidates;
    `k` keeps mnamer's match (rides the bulk import in overview mode).
    kind "nohit": the file has no provider hit — optionally offering the
    filename guess (no_guess=false config) as the `g` answer, marked
    [unverified]. Candidates AND typed ids are --test-previewed with the
    --id-* directive resolved at pick time, so the previewed move IS the
    executed one (run_picks re-uses the same directive). Returns
    ("pick", pick) | ("keep", None) | ("leave", None) | ("quit", None);
    EOF answers quit (remaining cards are left untouched).
    """
    roots = library_roots(lane["config"])
    basename = os.path.basename(r["source"])
    media_kind = "movie" if "movie" in (r["media"] or "").lower() else "series"
    box = Box(
        ui,
        f"FIX {idx}/{total} · {basename}",
        "suspicious" if kind == "suspicious" else "no hit",
    )
    if kind == "suspicious":
        mtitle, _ = matched_title(r, roots)
        box.plain(
            ui.g["collision"] + " mnamer matched: "
            + (mtitle or r["destination"] or "?"),
            ui.amber, indent="",
        )
        box.plain("flagged: " + " · ".join(r["suspect"]), ui.dim)
    if guess:
        box.plain(
            "g) guess: " + ui.clean(lib_rel(guess, roots)) + "  [unverified]",
            ui.amber, indent="",
        )

    # Research before flush: the tty-only spinner prints ahead of the frame
    # and erases itself, so piped/harness output never sees it at all.
    if sys.stdout.isatty():
        print(ui.dim("searching providers …"), end="", flush=True)
    q = suspicious_queries(r["basename"])
    cands, failed = search_candidates(
        q, media_kind, lane["episode_api"],
        tvmaze_fallback=(media_kind == "series"),
    )
    if sys.stdout.isatty():
        print("\r\033[2K", end="", flush=True)
    if failed:
        eprint(
            "   note: a provider search failed (network?) —"
            " candidates may be incomplete"
        )
    if cands:
        for i, c in enumerate(cands, 1):
            # fmt_cand indents for the old free-standing list; the card rows
            # all share Box.plain's indent.
            box.plain(
                ui.clean(fmt_cand(i, c)).lstrip(),
                ui.green if c["score"] >= 0.8 else ui.amber,
            )
    else:
        box.plain(ui.clean("(no research hits — i) type an id)"), ui.dim)
    keys = []
    if kind == "suspicious" and can_keep:
        keys.append("k) keep mnamer's match")
    keys.append("i) type an id")
    keys.append("q) leave the rest")
    box.plain("   ".join(keys), ui.dim)
    box.flush()

    opts = []
    if cands:
        opts.append(f"1-{len(cands)} = use match")
    if kind == "suspicious" and can_keep:
        opts.append("k = keep")
    if guess:
        opts.append("g = guess")
    opts.append("Enter = leave in lane")
    question = "pick [" + " · ".join(opts) + "]"
    short_opts = []
    if cands:
        short_opts.append(f"1-{len(cands)}")
    if kind == "suspicious" and can_keep:
        short_opts.append("k")
    if guess:
        short_opts.append("g")
    short_opts.append("Enter")
    short = "pick [" + "/".join(short_opts) + "]"

    while True:
        ans = box.ask(question, short)
        if ans is None:
            return ("quit", None)
        if cands and ans.isdigit() and 1 <= int(ans) <= len(cands):
            cand = cands[int(ans) - 1]
            try:
                directive = pick_directive(cand, lane)
            except Exception as exc:
                print(ui.red(f"   [{ui.g['fail']} id-resolve] {basename}: {exc}"))
                continue
            dest = preview_directive(mnamer, lane["config"], r["source"], directive)
            if not dest:
                print(ui.red(
                    f"   [{ui.g['fail']}] {directive[0]}={directive[1]} matched"
                    " nothing — pick again"
                ))
                continue
            print(ui.green(
                f"   [{ui.g['ok']}] will move to {ui.clean(lib_rel(dest, roots))}"
            ))
            return ("pick", {
                "rec": r,
                "guess": False,
                "cand": cand,
                "label": f"{cand['title']} ({cand['year'] or '?'})",
                "directive": directive,
            })
        if guess and ans == "g":
            print(ui.green(
                f"   [{ui.g['ok']}] will move to "
                f"{ui.clean(lib_rel(guess, roots))}  [unverified]"
            ))
            return ("pick", {"rec": r, "guess": True, "label": "filename guess"})
        if ans == "i":
            while True:
                raw = _ask(ui.bold("  id (e.g. 84261, tvdb-450094): "))
                if raw is None:
                    return ("quit", None)
                parsed = parse_manual_id(raw, media_kind, lane["episode_api"])
                if parsed[0] is None:
                    print(ui.red(f"   [{ui.g['fail']}] {parsed[1]}"))
                    continue
                directive = parsed
                dest = preview_directive(
                    mnamer, lane["config"], r["source"], directive
                )
                if not dest:
                    print(ui.red(
                        f"   [{ui.g['fail']}] {directive[0]}={directive[1]}"
                        " matched nothing — pick again"
                    ))
                    continue
                print(ui.green(
                    f"   [{ui.g['ok']}] will move to "
                    f"{ui.clean(lib_rel(dest, roots))}"
                ))
                return ("pick", {
                    "rec": r,
                    "guess": False,
                    "cand": None,
                    "label": f"typed {directive[0]}={directive[1]}",
                    "directive": directive,
                })
        if ans == "q":
            return ("quit", None)
        if kind == "suspicious" and can_keep and ans == "k":
            print(ui.green(
                f"   [{ui.g['ok']}] keeping mnamer's match — rides the bulk"
            ))
            return ("keep", None)
        return ("leave", None)  # Enter / anything else: leave in the lane


def lane_flow(lane, mnamer, ui, bulk=True, no_prompt=False, suggest=True):
    """Overview table + per-file fix cards + ONE plan-confirm exec round.

    One flow for every verb: mnamer's own --test pass (safe config) plus
    an always-on guess pass (no_guess=false config) feed ONE framed table
    — CONFIRMED / SUSPICIOUS / GUESSED / UNMATCHED / COLLISION / SKIPPED,
    with card i/n tags on the sections whose rows get cards — then ONE
    framed fix card per file that needs a decision: mnamer's match
    flagged by flag_suspicious (no_guess guards only zero-hit files), or
    a no-hit file (its filename guess is the card's `g` answer). Cards
    answer 1-n = researched match · g = guess · i = typed id · k = keep
    mnamer's match · Enter = leave in lane · q = leave the rest; every
    non-guess pick is resolved and --test-previewed at pick time.
    Everything accepted then moves in ONE plan round: overview (bulk=True)
    runs the confirmed rows in one mnamer call over EXPLICIT sources —
    never the lane dir (left-behind card rows must not be swept back in,
    and a target-less mnamer scans the CWD) — plus the picked fixes via
    per-file mnamer --id-* runs; review (bulk=False) never touches
    confirmed rows, only picks move. no-overwrite guards collisions in
    every case. --no-prompt: table + would-import summary only, nothing
    moves, no questions. Return codes: 0 = ran (or nothing to do) ·
    3 = declined at the final prompt · 1 = mnamer failure.
    """
    d = lane["dir"]
    if not os.path.isdir(d):
        print(ui.dim(f"\n== {lane['name']} lane: {d}"))
        print(ui.dim(ui.clean("   (directory does not exist — nothing to do)")))
        return 0
    before = count_mask(d)
    if before == 0:
        print(ui.dim(f"\n== {lane['name']} lane: {d}"))
        print("   no media files in lane")
        return 0
    eprint(ui.dim(f"scanning {lane['name']} lane …"))
    safe_recs, total = parse_mnamer_output(
        run_mnamer_test(mnamer, lane["config"], d)
    )
    fill_sources(safe_recs, d)
    if total is not None and total != len(safe_recs):
        eprint(
            f"   note: mnamer reported {total} files, parser saw {len(safe_recs)}"
            " (format drift? see header comment)"
        )
    roots = library_roots(lane["config"])
    confirmed = [r for r in safe_recs if r["status"] == "matched"]
    collision = [r for r in safe_recs if r["status"] == "collision"]
    unmatched = [r for r in safe_recs if r["status"] == "unmatched"]
    skipped = [r for r in safe_recs if r["status"] == "skipped"]
    for r in confirmed:
        r["suspect"] = flag_suspicious(r, roots)
    bulk_rows = [r for r in confirmed if not r["suspect"]]
    suspicious = [r for r in confirmed if r["suspect"]]

    # Guess pass, always on: what the no_guess=false config would name the
    # unmatched files. A guess moves a file ONLY when its card answer is g.
    guess_dest = {}
    try:
        grecs, _ = parse_mnamer_output(
            run_mnamer_test(mnamer, lane["guess_config"], d, verbose=False)
        )
        fill_sources(grecs, d)
        safe_matched = {r["basename"] for r in confirmed}
        for g in grecs:
            if g["status"] == "matched" and g["basename"] not in safe_matched:
                guess_dest[g["basename"]] = g["destination"]
    except Exception as exc:
        eprint(f"   guess preview failed: {exc}")
    guessed = [r for r in unmatched if r["basename"] in guess_dest]
    unmatched_rest = [r for r in unmatched if r["basename"] not in guess_dest]
    skipped_rest = [r for r in skipped if r["basename"] not in guess_dest]

    cards = (
        [("suspicious", r, None) for r in suspicious]
        + [("nohit", r, guess_dest[r["basename"]]) for r in guessed]
        + [("nohit", r, None) for r in unmatched_rest]
        + [("nohit", r, None) for r in skipped_rest]
    )
    total_cards = len(cards)

    # Destinations displayed relative to their common root (the library)
    # — absolute store paths would eat the whole line.
    dests = [r["destination"] for r in confirmed if r["destination"]]
    dests += [guess_dest[r["basename"]] for r in guessed]
    root = None
    if dests:
        root = (
            os.path.commonpath(dests)
            if len(dests) > 1
            else os.path.dirname(dests[0])
        )

    def disp(path):
        if not root:
            return path
        try:
            relp = os.path.relpath(path, root)
        except ValueError:
            return path
        return path if relp.startswith("..") else relp

    def card_tag(start, n):
        if not n or not total_cards:
            return None
        end = start + n - 1
        rng = str(start) if n == 1 else f"{start}–{end}"
        return f"{'card' if n == 1 else 'cards'} {rng}/{total_cards}"

    box = Box(ui, f"{lane['name'].upper()} · {d}", before)
    c1 = 1
    tag_susp = card_tag(c1, len(suspicious))
    c1 += len(suspicious)
    tag_guess = card_tag(c1, len(guessed))
    c1 += len(guessed)
    tag_unm = card_tag(c1, len(unmatched_rest))
    c1 += len(unmatched_rest)
    tag_skip = card_tag(c1, len(skipped_rest))

    if bulk_rows:
        head = (
            f"CONFIRMED ({len(bulk_rows)}) — provider match"
            if bulk
            else f"MATCHED ({len(bulk_rows)}) — not touched by review"
        )
        box.section("confirmed", ui.green, head)
        for i, r in enumerate(bulk_rows):
            box.row(
                f"{os.path.basename(r['source'])}  ·  {r['size'] or '?'}",
                ui.green, last=(i == len(bulk_rows) - 1),
            )
            box.sub(disp(r["destination"]), ui.green)
    if suspicious:
        box.section(
            "collision", ui.amber,
            f"SUSPICIOUS ({len(suspicious)}) — mnamer's match looks wrong",
            tag_susp,
        )
        for i, r in enumerate(suspicious):
            box.row(
                f"{os.path.basename(r['source'])}  ·  {r['size'] or '?'}",
                ui.amber, last=(i == len(suspicious) - 1),
            )
            box.sub(disp(r["destination"]), ui.amber)
    if guessed:
        box.section(
            "guessed", ui.amber,
            f"GUESSED ({len(guessed)}) — no provider hit",
            tag_guess,
        )
        for i, r in enumerate(guessed):
            box.row(
                f"{os.path.basename(r['source'])}  ·  {r['size'] or '?'}",
                ui.amber, last=(i == len(guessed) - 1),
            )
            box.sub(disp(guess_dest[r["basename"]]), ui.amber)
    if collision:
        box.section(
            "collision", ui.red,
            f"COLLISION ({len(collision)}) — destination exists, kept as-is",
        )
        for i, r in enumerate(collision):
            box.row(
                os.path.basename(r["source"]), ui.red,
                last=(i == len(collision) - 1),
            )
    if unmatched_rest:
        box.section(
            "nomatch", ui.dim,
            f"UNMATCHED ({len(unmatched_rest)}) — stay in the lane",
            tag_unm,
        )
        for i, r in enumerate(unmatched_rest):
            box.row(
                f"{os.path.basename(r['source'])}  ·  {r['reason'] or 'no hit'}",
                ui.dim, last=(i == len(unmatched_rest) - 1),
            )
    if skipped_rest:
        box.section(
            "nomatch", ui.dim, f"SKIPPED ({len(skipped_rest)})", tag_skip,
        )
        for i, r in enumerate(skipped_rest):
            box.row(
                f"{os.path.basename(r['source'])}  ·  {r['reason'] or 'no hit'}",
                ui.dim, last=(i == len(skipped_rest) - 1),
            )
    if not safe_recs:
        box.section("nomatch", ui.dim, "no media files found")
    box.flush()

    if no_prompt:
        box.close()
        parts = []
        if bulk_rows:
            parts.append(f"{len(bulk_rows)} confirmed")
        if total_cards:
            parts.append(f"{total_cards} to pick")
        if parts:
            print(ui.dim(ui.clean("   would import: " + " · ".join(parts))))
        else:
            print(ui.dim("   nothing would move"))
        return 0
    if not suggest:
        box.close()
        print(ui.dim(ui.clean("   (--no-suggest: table only)")))
        return 0

    picks, keeps = [], []
    for i, (kind, r, guess) in enumerate(cards, 1):
        res, pick = fix_card(
            lane, mnamer, ui, kind, r, i, total_cards,
            guess=guess, can_keep=bulk,
        )
        if res == "pick":
            picks.append(pick)
        elif res == "keep":
            keeps.append(r)
        elif res == "quit":
            break
    bulk_rows = bulk_rows + keeps
    plan_rows = bulk_rows if bulk else []
    if not plan_rows and not picks:
        print(ui.dim(ui.clean(
            "   nothing accepted — files stay in the lane"
            if bulk else "   no picks — nothing moves"
        )))
        return 0

    plan_box = Box(ui, "IMPORT PLAN", len(plan_rows) + len(picks))
    if plan_rows:
        plan_box.section(
            "confirmed", ui.green, f"{len(plan_rows)} confirmed — as listed above"
        )
    if picks:
        plan_box.section("pick", ui.amber, f"{len(picks)} fixed by you")
        for p in picks:
            plan_box.sub(
                f"{os.path.basename(p['rec']['source'])} ← {p['label']}", ui.amber
            )
    left = total_cards - len(picks) - len(keeps)
    if left:
        plan_box.section("nomatch", ui.dim, f"{left} left in the lane")
    plan_box.flush()

    n = len(plan_rows) + len(picks)
    question = (
        f"import these {n} files? [y/N]"
        if bulk
        else f"move these {n} files? [y/N]"
    )
    ans = plan_box.ask(question)
    if ans != "y":
        print(ui.dim(ui.clean("declined — nothing was changed")))
        return 3

    # Bulk run over EXPLICIT sources only — never the lane dir, which
    # would sweep the left-behind card rows back in.
    rc_bulk = 0
    if bulk and plan_rows:
        sources = [r["source"] for r in plan_rows]
        proc = subprocess.run(
            [mnamer, "--config-path", lane["config"], "--no-style", *sources],
            capture_output=True,
            text=True,
            timeout=1800,
        )
        if proc.returncode != 0:
            eprint(f"   mnamer exited {proc.returncode}: {proc.stderr.strip()[:300]}")
            rc_bulk = 1
    ok, n_picks = run_picks(lane, mnamer, picks, ui)
    if bulk:
        after = count_mask(d)
        print(
            ui.green(f"  {ui.g['ok']} imported: {before - after}")
            + ui.dim(ui.clean(f" — left in lane: {after}"))
        )
        if left:
            print(ui.amber(ui.clean(
                f"   [{ui.g['collision']}] {left} card file(s) still in the"
                " lane — run overview again to fix them"
            )))
    else:
        print(
            f"done: {ok}/{n_picks} applied — leftovers stay in the lane;"
            " re-run overview for the rest"
        )
    return 1 if (rc_bulk or ok < n_picks) else 0
def run_picks(lane, mnamer, picks, ui):
    """Execute picks without asking. Returns (ok, total).

    Card picks carry a directive resolved + previewed at pick time
    (fix_card) — the previewed move IS the executed one. The bare-candidate
    branch below stays as the fallback and resolves here."""
    ok = 0
    for p in picks:
        if p.get("directive"):
            flag, prov_id = p["directive"]
            argv = [
                mnamer,
                "--config-path",
                lane["config"],
                "--no-style",
                flag,
                str(prov_id),
                "--",
                p["rec"]["source"],
            ]
        elif p["guess"]:
            argv = [
                mnamer,
                "--config-path",
                lane["guess_config"],
                "--no-style",
                "--",
                p["rec"]["source"],
            ]
        else:
            c = p["cand"]
            # One resolver for every provider shape (tmdb movie, tmdb-tv
            # series, tvmaze direct/tvdb) — the review table can carry
            # tvmaze candidates since the second-opinion research.
            try:
                flag, prov_id = pick_directive(c, lane)
            except Exception as exc:
                print(ui.red(f"   [{ui.g['fail']} id-resolve] {p['rec']['basename']}: {exc}"))
                continue
            argv = [
                mnamer,
                "--config-path",
                lane["config"],
                "--no-style",
                flag,
                str(prov_id),
                "--",
                p["rec"]["source"],
            ]
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=900)
        if proc.returncode == 0:
            ok += 1
            print(ui.green(f"   [{ui.g['ok']}] {p['rec']['basename']} <- {p['label']}"))
        else:
            print(ui.red(f"   [{ui.g['fail']} rc={proc.returncode}] {p['rec']['basename']} <- {p['label']}"))
    return ok, len(picks)


def main():
    ap = argparse.ArgumentParser(
        prog="mnamer-tools",
        description="Lane overview table + one fix card per file that needs"
        " a decision (1-n researched match, g = filename guess, i = typed"
        " id, k = keep mnamer's match, Enter = leave in lane, q = leave the"
        " rest), executed through mnamer --id-* directives and — overview"
        " mode — one bulk import of the confirmed rows (never moves files"
        " itself).",
    )
    ap.add_argument("--mnamer", required=True, help="mnamer executable path")
    ap.add_argument(
        "--mode",
        choices=("overview", "review"),
        default="overview",
        help="overview = table + cards + bulk import of confirmed rows;"
        " review = same cards over every lane, only picked renames move",
    )
    ap.add_argument(
        "--lane",
        action="append",
        default=[],
        metavar="NAME:DIR:CONFIG:EPISODE_API:GUESS_CONFIG",
        help="lane to process (repeatable)",
    )
    ap.add_argument(
        "--no-prompt",
        action="store_true",
        help="overview only: print the table + a would-import summary,"
        " move nothing, ask nothing",
    )
    ap.add_argument(
        "--no-suggest",
        action="store_true",
        help="review only: table only — no provider searches, no prompts",
    )
    ap.add_argument(
        "--ascii",
        action="store_true",
        help="pure-ASCII glyphs (no unicode box drawing)",
    )
    args = ap.parse_args()
    ui = UI(ascii_mode=args.ascii)
    if args.no_prompt and args.mode != "overview":
        ap.error("--no-prompt is only valid with --mode overview")
    if args.no_suggest and args.mode != "review":
        ap.error("--no-suggest is only valid with --mode review")

    lanes = []
    for raw in args.lane:
        parts = raw.split(":", 4)
        if len(parts) != 5 or not all(parts):
            eprint(f"bad --lane (need NAME:DIR:CONFIG:EPISODE_API:GUESS_CONFIG): {raw}")
            return 2
        names = ("name", "dir", "config", "episode_api", "guess_config")
        lanes.append(dict(zip(names, parts)))

    rc = 0
    declined = False
    try:
        for lane in lanes:
            r = lane_flow(
                lane,
                args.mnamer,
                ui,
                bulk=(args.mode == "overview"),
                no_prompt=args.no_prompt,
                suggest=not args.no_suggest,
            )
            if r == 3:
                declined = True
            else:
                rc |= r
    except KeyboardInterrupt:
        print("\ninterrupted — nothing else was changed")
        return 130
    # A decline never masks a failure: exit 3 only when nothing failed.
    if declined and rc == 0:
        rc = 3
    return rc


if __name__ == "__main__":
    sys.exit(main())
