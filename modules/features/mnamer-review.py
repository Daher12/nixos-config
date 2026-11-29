#!/usr/bin/env python3
# mnamer-review — lane overview table + fix cards + picked/bulk execution.
#
# The whole interactive surface of mnamer-tools (overview / kinder-overview
# / review) is ONE flow: parses mnamer's OWN --test output (so the preview
# is by construction what a real import would do) for the safe config AND
# the guess config, splits the lane into CONFIRMED / SUSPICIOUS / GUESSED /
# UNMATCHED / COLLISION / SKIPPED, then offers ONE framed fix card per
# DECISION: a single file, or every episode of one series that needs one
# (mnamer's match flagged by the wrong-match screen flag_suspicious —
# no_guess only guards zero-hit files — or a no-hit file with its filename
# guess as the `g` answer). A series card answers once for ALL its files:
# one id, one preview, one mnamer run. Cards research rename suggestions
# via direct TMDb/TvMaze queries (language=de, ae/ue/oe<->ä/ü/ö, und/and,
# loose variants — the known scene-name failure class) and execute PICKED
# renames through mnamer's --id-* directives. `n` renames files into
# SxxExx episode names — numbered movie cards ("Yakari 01.mkv" class,
# season + first-episode prompts) and season-less episode files
# ("Yakari 01 <title>.avi", one season prompt, own numbers kept) — the
# ONE place this script renames files, always inside the lane, with a
# build-then-rename collision check and rollback. mnamer's name match on
# the new names is then SHOWN on the card and rides the bulk only on an
# explicit `k`: its search falls through to near-homographs ("Yakari" ->
# "Màkari") that no title similarity separates. The only other file the
# script ever creates is an empty transient probe used to tell whether a
# FOLDER name alone triggers mnamer's parse crash (removed immediately).
# When mnamer 2.6.0 crashes (see mnamer_crashed) the lane is rescanned
# file-by-file, honouring mnamer's ignore list, and each crashing file
# gets a card naming the cause and the fix. Everything else
# is applied by mnamer, which enforces all formatting, destination and
# no-overwrite rules. Overview mode additionally imports the confirmed
# rows in one bulk run after the final y/N; review mode never touches
# confirmed rows.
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
import urllib.error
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
        long one wouldn't fit; the [y/N] option tail is NEVER truncated. The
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


def _parse_params(lines):
    """{series, name, season, episode} from mnamer's `search parameters` block.

    mnamer 2.6.0 prints one ` - key = value` line per field (probed live
    2026-11-29); parse that per line, with a tolerant whole-blob fallback
    should a future version print a single dict repr instead. Never
    ast.literal_eval — the block is display output, not data. Episodes
    carry series/season/episode, movies carry name, dated names carry
    date — absent fields stay None."""
    out = {"series": None, "name": None, "season": None, "episode": None,
           "date": None}
    kv = {}
    for line in lines:
        m = re.match(r"^\s*-\s*([\w ]+?)\s*=\s*(.*)$", line)
        if m:
            kv[m.group(1).strip()] = m.group(2).strip()

    def grab(key):
        v = kv.get(key)
        if v is None:
            return None
        v = v.strip().strip("'\"")
        return None if v in ("", "None") else v  # mnamer prints None fields

    out["series"] = grab("series")
    out["name"] = grab("name")
    out["date"] = grab("date")
    for key in ("season", "episode"):
        v = grab(key)
        if v and v.isdigit():
            out[key] = int(v)
    if out["series"] is None and lines:
        blob = " ".join(lines)
        m = re.search(r"\bseries['\"]?\s*[:=]\s*['\"]?(.+?)['\"]?(?:,\s|\}|$)", blob)
        if m:
            out["series"] = m.group(1).strip() or None
        for key in ("season", "episode"):
            m = re.search(rf"\b{key}['\"]?\s*[:=]\s*(\d+)", blob)
            if m:
                out[key] = int(m.group(1))
    return out


def parse_mnamer_output(text):
    """Parse `--test --batch --verbose --no-style` output into records.

    Per-file sequence (mnamer 2.6.0 frontends.py): heading
    `Processing <type> "<file>" (<size>)`, then (verbose) the absolute
    source path, then the `search parameters` block (what mnamer parsed
    from the filename — series/season/episode land in the record's
    "parsed"), then the verdict: `moving to <dest>` |
    `skipping (--no-guess|--no-overwrite|user request)` |
    `no matches found` | `network error`.
    """
    records = []
    cur = None
    params = None
    for raw in text.splitlines():
        line = raw.rstrip()
        if params is not None:
            # The block ends at the first empty line (frontends.py prints
            # one right after the dict) — or at a verdict line, should a
            # future version drop that blank.
            if not line or re.match(
                r"^(moving to |skipping \(|no matches found$|network error$)",
                line,
            ):
                if cur is not None:
                    cur["parsed"] = _parse_params(params)
                params = None
                if not line:
                    continue
            else:
                params.append(line)
                continue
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
                "parsed": None,
            }
            records.append(cur)
            continue
        if cur is None:
            continue
        # verbose debug line: the absolute source path (exists on disk)
        if cur["source"] is None and line.startswith("/") and os.path.exists(line):
            cur["source"] = line
            continue
        if line.strip() == "search parameters":
            params = []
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
    # target: one path or a list — a series pick previews ALL its files
    # in ONE mnamer call (the --id-* directive is session-wide; each file
    # keeps its own season/episode from its name).
    argv = [mnamer, "--config-path", config, "--test", "--batch"]
    if verbose:
        argv.append("--verbose")
    argv += ["--no-style"]
    if extra:
        argv += extra
    argv += target if isinstance(target, list) else [target]
    proc = subprocess.run(argv, capture_output=True, text=True, timeout=900)
    if proc.returncode != 0 and not proc.stdout.strip():
        eprint(f"  mnamer exited {proc.returncode}: {proc.stderr.strip()[:300]}")
    return proc.stdout


def mnamer_crashed(text):
    """True when mnamer aborted with its crash report.

    Upstream 2.6.0 bug (probed live 2026-11-30): Target._parse assigns
    guessit's `language` unguarded, and mnamer's Language.parse rejects
    codes it doesn't know ("und", "sam", ...). guessit reads the WHOLE
    path, so whether it fires depends on file AND folder names —
    "Yakari 01 Yakari und Grosser Adler.avi" crashes (read as title,
    episode, episode-title, language "und"), "Tom und Jerry.avi" does
    not, and a neutral file inside a folder named "…und…" crashes on the
    folder alone. Targets are all parsed up front, so a crash aborts the
    whole run before any file is processed."""
    return "CRASH REPORT BEGIN" in text


def lane_ignore(config_path):
    """The lane config's `ignore` regexes — mnamer drops matching paths
    (full absolute path, case-insensitive: utils.filter_blacklist), so a
    crash recovery must drop them too or it would card files mnamer never
    meant to see (the main lane ignores the whole kinder subtree)."""
    try:
        with open(config_path, encoding="utf-8") as fh:
            return [p for p in json.load(fh).get("ignore", []) if p]
    except Exception:
        return []


def is_ignored(path, patterns):
    return any(re.search(p, str(path), re.IGNORECASE) for p in patterns)


def folder_triggers_crash(mnamer, dirp):
    """True when mnamer's parse crash comes from the FOLDER name alone: a
    neutral-named probe file created inside it crashes too. The probe is
    an empty file that exists only for this call (always removed)."""
    probe = os.path.join(dirp, "zz-crash-probe.mkv")
    try:
        with open(probe, "w"):
            pass
        out = subprocess.run(
            [mnamer, "--config-ignore", "--test", "--batch", "--no-style",
             "--", probe],
            capture_output=True,
            text=True,
            timeout=120,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    finally:
        try:
            os.remove(probe)
        except OSError:
            pass
    return mnamer_crashed(out)


def _crash_record(path):
    """Synthetic unmatched record for a file mnamer crashed parsing. The
    series/number guess comes from the filename, so the card's `n` answer
    can still renumber it. No id or pick can ever work on such a file —
    every mnamer call on it crashes — renaming is the only fix."""
    stem = os.path.splitext(os.path.basename(path))[0]
    m = _FIRST_NUM.search(stem)
    ep = None
    if m:
        digits = m.group(0).strip(" ._-\t")
        if digits.isdigit():
            ep = int(digits)
    return {
        "basename": os.path.basename(path),
        "size": None,
        "source": path,
        "media": "",  # unknown — rides as series-kind
        "status": "unmatched",
        "destination": None,
        "reason": "mnamer crashed parsing this file",
        "crashed": True,
        "crash_folder": None,  # set when the folder name is the trigger
        "parsed": {
            "series": _first_num_prefix(stem),
            "name": None,
            "season": None,
            "episode": ep,
            "date": None,
        },
    }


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

    Accepts "<id>", "<provider>-<id>" and "<provider>:<id>"
    (tmdb|tvdb|tvmaze). A bare id defaults to the lane's episode provider
    on series rows and tmdb on movie rows. Cross-kind combos are rejected
    with a hint (mnamer's --id-tmdb is movie-side; --id-tvdb/--id-tvmaze
    are episode-side)."""
    text = (text or "").strip().lower()
    if not text:
        return None, "empty id"
    if "-" not in text and ":" in text:
        head = text.split(":", 1)[0]
        if head in PROVIDERS:
            text = text.replace(":", "-", 1)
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
        return None, (
            "mnamer sees this as a movie (no S01E01 in the name) — a series"
            " id needs names like Yakari.S01E01.mkv"
        )
    if not ident.isdigit():
        return None, "ids are numeric (e.g. 84261 or tvdb-450094)"
    return "--id-" + prov, ident


def preview_directive(mnamer, config, sources, directive):
    """Per-source outcome a forced id would produce, in input order.

    ONE --test call over ALL sources (a series pick previews every one of
    its files in a single run) with the --id-* directive resolved at pick
    time; returns [{"source", "dest", "status", "reason", "parsed"}] — a
    source mnamer never mentions gets status "missing". The id+test combo
    is live-verified against mnamer 2.6.0 (2026-11-27)."""
    flag, ident = directive
    raw = run_mnamer_test(
        mnamer, config, sources, verbose=True, extra=[flag, str(ident)]
    )
    recs, _ = parse_mnamer_output(raw)
    crashed = mnamer_crashed(raw)
    by_src = {}
    by_base = {}
    for r in recs:
        if r["source"]:
            by_src[r["source"]] = r
        else:
            by_base.setdefault(r["basename"], []).append(r)
    out = []
    for src in sources:
        rec = by_src.get(src)
        if rec is None:
            cands = by_base.get(os.path.basename(src), [])
            rec = next((c for c in cands if c["source"] is None), None) or (
                cands[0] if cands else None
            )
        if rec is None:
            out.append({
                "source": src,
                "dest": None,
                "status": "crashed" if crashed else "missing",
                "reason": None,
                "parsed": None,
            })
        else:
            out.append({
                "source": src,
                "dest": rec["destination"],
                "status": rec["status"],
                "reason": rec["reason"],
                "parsed": rec["parsed"],
            })
    return out


# ------------------------------------------------------------------ lanes


def count_mask(dirp):
    """Media-mask file count (same mask mnamer crawls with)."""
    n = 0
    for _root, _dirs, files in os.walk(dirp):
        n += sum(1 for f in files if f.rsplit(".", 1)[-1].lower() in MASK)
    return n


# -------------------------------------------------- grouping + renumbering


def media_kind(r):
    """Movie/series verdict from mnamer's own heading word."""
    return "movie" if "movie" in (r["media"] or "").lower() else "series"


def _row_why(row):
    """Per-row failure reason for a preview miss (human-readable)."""
    if row["status"] == "crashed":
        return (
            "mnamer crashed parsing this file (upstream parse bug) —"
            " answer n to rename it, or fix the name"
        )
    if row["status"] == "collision":
        return "already in the library (destination exists)"
    if row["status"] == "missing":
        return "mnamer never reported this file"
    if row["reason"] == "network error":
        return "provider did not answer"
    if row["status"] == "skipped":
        return f"skipped ({row['reason'] or '?'})"
    if row["reason"] in ("--no-guess", "no matches found"):
        return "no match on the provider"
    return row["reason"] or "no hit"


# A trailing STANDALONE 1-3 digit number ("Yakari 1", "Folge 01") — the
# separator (or start-of-stem) requirement keeps a year's last digits
# from counting ("Some Movie 2019" is not a numbered file).
_TRAIL_NUM = re.compile(r"(?:^|[\s._-])\d{1,3}$")


def numbered_stem(src):
    """Filename stem minus its trailing standalone number, or None when
    the name has no such number ("Yakari 1.mkv" -> "Yakari", a bare
    "12.mkv" -> None, "Some Movie 2019.mkv" -> None)."""
    stem = os.path.splitext(os.path.basename(src))[0]
    m = _TRAIL_NUM.search(stem)
    if not m:
        return None
    return stem[: m.start()].rstrip(" ._-") or None


def group_cards(rows, lane_dir):
    """Merge flat card rows into decision cards, first-appearance order.

    A card is ONE decision: every no-hit or wrong-match episode of the
    same series shares one card (one id, one preview, one mnamer run);
    movie rows stay one-per-file. Series rows group by their parsed
    series name; without one, by their directory — unless that is the
    lane root itself (files dumped at lane top level share nothing).
    rows: [(card_kind, row, guess)] in the flat order."""
    lane_dir = os.path.normpath(lane_dir)
    cards = []
    index = {}
    for kind, r, guess in rows:
        if media_kind(r) == "series":
            series = (r.get("parsed") or {}).get("series")
            if series:
                key = ("series", series.lower())
            else:
                parent = os.path.normpath(os.path.dirname(r["source"] or ""))
                if parent and parent != lane_dir:
                    key = ("dir", parent)
                else:
                    key = ("file", r["source"])
        else:
            key = ("file", r["source"])
        card = index.get(key)
        if card is None:
            card = {"key": key, "members": []}
            index[key] = card
            cards.append(card)
        card["members"].append({"row": r, "card_kind": kind, "guess": guess})
    return cards


def _rename_all(renames, ui):
    """Apply (old, new) rename pairs: refuse on any existing or colliding
    target (nothing renamed), rename with rollback. True on success."""
    blocked = next((dst for _s, dst in renames if os.path.exists(dst)), None)
    names = [dst for _s, dst in renames]
    if len(set(names)) != len(names) or blocked:
        print(ui.red(
            "   [✗] target already exists: "
            + ui.clean(blocked or names[0])
            + " — nothing renamed"
        ))
        return False
    done = []
    try:
        for src, dst in renames:
            os.rename(src, dst)
            done.append(dst)
    except OSError as exc:
        for i, dst in enumerate(done):
            try:
                os.rename(dst, renames[i][0])
            except OSError:
                pass
        print(ui.red(f"   [✗] rename failed ({exc}) — rolled back"))
        return False
    if done:
        span = (
            f"{os.path.basename(done[0])} {ui.g['ell']} {os.path.basename(done[-1])}"
            if len(done) > 1
            else os.path.basename(done[0])
        )
        print(ui.green(f"   [{ui.g['ok']}] renamed in the lane: {ui.clean(span)}"))
    return True


def renumber_group(sources, ui):
    """Rename numbered sibling files in the lane to SxxExx episode names.

    "Yakari 01.mkv" class: order by trailing number (missing sorts last,
    ties by name), ask for season and first episode, build ALL targets
    first and refuse on any collision (nothing renamed), then rename with
    rollback. Returns the (old, new) pairs in episode order — every source,
    renamed or not — or None when the user backed out or a target existed."""
    def order_key(src):
        stem = os.path.splitext(os.path.basename(src))[0]
        m = re.search(r"(\d{1,3})$", stem)
        return (int(m.group(1)) if m else 10 ** 6, src)

    ordered = sorted(sources, key=order_key)
    season_raw = _ask(ui.bold("  season [1]: "))
    if season_raw is None:
        return None
    first_raw = _ask(ui.bold("  first episode [1]: "))
    if first_raw is None:
        return None
    season_raw = season_raw or "1"
    first_raw = first_raw or "1"
    if not season_raw.isdigit() or not first_raw.isdigit():
        print(ui.red("   [✗] season/episode must be numbers — nothing renamed"))
        return None
    season_i, ep_i = int(season_raw), int(first_raw)

    print(ui.dim(ui.clean(
        "   order: " + ", ".join(os.path.basename(s) for s in ordered)
    )))
    targets = []  # (old, new) in episode order — every source, renamed or not
    renames = []  # the subset whose name actually changes
    for src in ordered:
        _stem, ext = os.path.splitext(os.path.basename(src))
        stem = numbered_stem(src) or "episode"
        dst = os.path.join(
            os.path.dirname(src), f"{stem}.S{season_i:02d}E{ep_i:02d}{ext}"
        )
        targets.append((src, dst))
        if dst != src:
            renames.append((src, dst))
        ep_i += 1
    if not _rename_all(renames, ui):
        return None
    return targets


# First STANDALONE 1-3 digit token ("Yakari 01 Yakari und Grosser Adler"):
# the number mnamer parsed mid-name, used to split off a series prefix.
_FIRST_NUM = re.compile(r"(?:^|[\s._-])\d{1,3}(?:[\s._-]|$)")
_HOSTILE = re.compile(r'[\\/:*?"<>|]')


def _first_num_prefix(stem):
    """Stem prefix before its first standalone number, or None.
    "Yakari 01 Yakari und Grosser Adler" -> "Yakari"."""
    m = _FIRST_NUM.search(stem)
    if not m or not stem[: m.start()].strip(" ._-"):
        return None
    return stem[: m.start()].rstrip(" ._-")


def renumber_episodes(rows, ui):
    """Rename season-less episode files to SxxExx names.

    "Yakari 01 Yakari und Grosser Adler.avi" class: mnamer parsed a number
    but no season. ONE season prompt; each file's parsed number stays its
    episode number; stem = mnamer's parsed series (fallback: the filename
    prefix before the number). Rows that already carry a season, or whose
    number/stem cannot be derived, are left as-is. Returns the (old, new)
    pairs for every handled row — renamed or not — or None when the user
    backed out or nothing was numberable."""
    season_raw = _ask(ui.bold("  season [1]: "))
    if season_raw is None:
        return None
    season_raw = season_raw or "1"
    if not season_raw.isdigit():
        print(ui.red("   [✗] season must be a number — nothing renamed"))
        return None
    season_i = int(season_raw)

    todo, skipped = [], []
    for r in rows:
        p = r.get("parsed") or {}
        if p.get("season") is not None:
            skipped.append(r)  # already placeable — left untouched
            continue
        ep = p.get("episode")
        stem = p.get("series")
        if stem:
            stem = _HOSTILE.sub("", stem).strip(" ._-")
        if not stem:
            stem = _first_num_prefix(
                os.path.splitext(os.path.basename(r["source"]))[0]
            )
        if ep is None or not stem:
            skipped.append(r)
            continue
        ext = os.path.splitext(r["source"])[1]
        dst = os.path.join(
            os.path.dirname(r["source"]), f"{stem}.S{season_i:02d}E{ep:02d}{ext}"
        )
        todo.append((r["source"], dst, ep))
    if not todo:
        print(ui.red("   [✗] no numberable files — nothing renamed"))
        return None
    clash = {}
    for s, d, _e in todo:
        clash.setdefault(d, []).append(s)
    dup = next(((d, srcs) for d, srcs in clash.items() if len(srcs) > 1), None)
    if dup:
        # Two files carry the same parsed number — say so instead of the
        # generic target-exists refusal (which would look like a stale file).
        print(ui.red(
            "   [✗] two files would become "
            + ui.clean(os.path.basename(dup[0]))
            + ": "
            + ui.clean(", ".join(os.path.basename(s) for s in dup[1]))
            + " — same episode number; rename one of them by hand"
        ))
        return None
    todo.sort(key=lambda t: (t[2], t[0]))
    if skipped:
        print(ui.dim(ui.clean(
            "   left as-is: "
            + ", ".join(os.path.basename(r["source"]) for r in skipped)
        )))
    print(ui.dim(ui.clean(
        "   order: " + ", ".join(os.path.basename(s) for s, _d, _e in todo)
    )))
    renames = [(s, d) for s, d, _e in todo if d != s]
    if not _rename_all(renames, ui):
        return None
    return [(s, d) for s, d, _e in todo]


def explain_failure(lane, directive, rows):
    """A human reason for a failed series-id preview, or None.

    Only speaks for --id-tvmaze/--id-tvdb previews that produced no
    destination at all: distinguishes a wrong id namespace (no such
    show), episode numbers TVMaze does not list, and a dead provider —
    the cases that used to all print the same "matched nothing"."""
    flag, ident = directive
    if flag == "--id-tmdb" or not rows:
        return None
    try:
        if flag == "--id-tvdb":
            show = http_json(
                "https://api.tvmaze.com/lookup/shows",
                params={"thetvdb": str(ident)},
            )
        else:
            show = http_json(f"https://api.tvmaze.com/shows/{ident}")
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            hint = (
                " — a TVDb id? type tvdb-" + str(ident)
                if flag == "--id-tvmaze"
                else ""
            )
            return f"TVMaze has no show {ident}{hint}"
        return (
            "TVMaze did not answer from this machine —"
            " network or rate limit, try again"
        )
    except Exception:
        return (
            "TVMaze did not answer from this machine —"
            " network or rate limit, try again"
        )
    if isinstance(show, list):  # lookup answers one show; stay defensive
        show = show[0] if show else None
    if not isinstance(show, dict) or not show.get("id"):
        return None
    tvmaze_id = show["id"]
    name = show.get("name") or "?"
    try:
        eps = http_json(
            f"https://api.tvmaze.com/shows/{tvmaze_id}/episodes",
            params={"specials": 0},
        )
    except Exception:
        return None  # the show exists — its episode list is not the blocker to name
    if not isinstance(eps, list):
        return None
    seasons = sorted({e.get("season") for e in eps if e.get("season") is not None})
    # TVMaze names an episode's number `number` (no `episode` key) — the
    # same field mnamer's own TvMaze provider reads.
    have = {(e.get("season"), e.get("number")) for e in eps}
    by_number = {}
    for ep in eps:
        if ep.get("number") is not None:
            by_number.setdefault(ep["number"], ep)
    for r in rows:
        if r["status"] in ("collision", "crashed"):
            continue
        p = r.get("parsed") or {}
        s, e = p.get("season"), p.get("episode")
        if s is not None and e is not None:
            if (s, e) in have:
                # Numbering is fine — mnamer missed an episode TVMaze does
                # list, so this was mnamer's own lookup failing.
                return (
                    f"TVMaze lists S{s:02d}E{e:02d} for \"{name}\" — mnamer's"
                    " own lookup failed anyway (timeout or rate limit? try again)"
                )
            span = (
                f"seasons {seasons[0]}-{seasons[-1]}"
                if len(seasons) > 1
                else (f"season {seasons[0]}" if seasons else "no seasons")
            )
            return (
                f"S{s:02d}E{e:02d} is not in TVMaze's list for \"{name}\""
                f" ({span}, {len(eps)} episodes)"
            )
        date = p.get("date")
        if date:
            # mnamer looks a dated name up BY AIR DATE (providers.py
            # _lookup_with_id_and_date) — not by number, not "first episode".
            airing = next((ep for ep in eps if ep.get("airdate") == date), None)
            if airing is None:
                return (
                    f"mnamer read the name as air date {date} and looks the"
                    f" episode up by date — TVMaze lists no episode of"
                    f" \"{name}\" airing that day"
                )
            return (
                f"mnamer looks this up by its air date {date} (TVMaze lists"
                f" S{airing.get('season') or 0:02d}E{airing.get('number') or 0:02d}"
                " that day) — its lookup failed anyway (timeout or rate"
                " limit? retry)"
            )
        # Season-less (or fully unnumbered) name: mnamer does NOT need
        # SxxExx here — with an id it falls back to the first episode with
        # that number in airing order. A failed preview is therefore
        # mnamer's own lookup failing, not the filename.
        if e is not None:
            first = by_number.get(e)
            if first is None:
                return (
                    f"TVMaze has no episode numbered {e} for \"{name}\""
                    f" ({len(eps)} episodes)"
                )
            return (
                "no season in the name — mnamer falls back to the first"
                f" episode with that number"
                f" (S{first.get('season') or 0:02d}E{first.get('number') or 0:02d});"
                " its lookup failed anyway (timeout or rate limit? retry)"
            )
        first = next((ep for ep in eps if ep.get("number") is not None), None)
        if first is None:
            return f"TVMaze lists no episodes for \"{name}\""
        return (
            "no season/episode in the name — mnamer would take the show's"
            f" first episode (S{first.get('season') or 0:02d}E{first.get('number') or 0:02d});"
            " its lookup failed anyway (timeout or rate limit? retry)"
        )
    return None


# ------------------------------------------------------- fix cards + flow


def fix_card(lane, mnamer, ui, card, idx, total, can_keep=True, num_pool=()):
    """One framed FIX card per DECISION: a single file, or every episode
    of one series that needs one.

    kind "suspicious": mnamer's match was flagged (flag_suspicious) — the
    card shows the match, the flag reasons and researched top-3 candidates;
    `k` keeps mnamer's match for the flagged rows (rides the bulk import in
    overview mode). kind "nohit": the file(s) have no provider hit —
    optionally offering the filename guess (no_guess=false config) as the
    `g` answer, marked [unverified]. Candidates AND typed ids are
    --test-previewed with the --id-* directive resolved at pick time over
    ALL member sources (one preview, one mnamer run — files the id cannot
    place are named and stay in the lane), so the previewed move IS the
    executed one (run_picks re-uses the same directive). `n` (numbered
    movie cards) renames the siblings into SxxExx names and re-renders the
    card as a series card. Returns ("pick", pick) | ("keep", rows) |
    ("leave", None) | ("quit", None); EOF answers quit (remaining cards
    are left untouched)."""
    roots = library_roots(lane["config"])
    members = card["members"]
    while True:  # outer loop: re-rendered after `n` renumbered the files
        rows = [m["row"] for m in members]
        first = rows[0]
        kind = (
            "suspicious"
            if any(m["card_kind"] == "suspicious" for m in members)
            else "nohit"
        )
        mk = media_kind(first)
        guesses = [m["guess"] for m in members if m["guess"]]
        basename = os.path.basename(first["source"])
        multi = len(rows) > 1
        sources = [r["source"] for r in rows]
        # `n` exists only for numbered movie cards ("Yakari 1.mkv" class):
        # the siblings renumber alongside the card's own file. Siblings
        # already picked or renumbered from another card are left alone.
        pool_by_src = {o["source"]: o for o in num_pool}
        sib = [
            s
            for s in (first.get("num_siblings") or [])
            if s not in sources
            and not pool_by_src.get(s, {}).get("consumed")
            and not pool_by_src.get(s, {}).get("drop_card")
        ]
        numbered = kind == "nohit" and mk == "movie" and bool(sib)

        # Season-less series rows ("Yakari 01 <title>.avi" class): mnamer
        # parsed a number but no season — `n` renumbers them with one
        # season prompt (the file's own number stays the episode number).
        def _numberable(r):
            p = r.get("parsed") or {}
            return (
                media_kind(r) == "series"
                and p.get("season") is None
                and p.get("episode") is not None
            )

        sl_rows = [r for r in rows if _numberable(r)]
        seasonless = bool(sl_rows)
        all_crashed = all(m["row"].get("crashed") for m in members)
        if any(m["row"].get("crash_folder") for m in members):
            numbered = seasonless = False  # renaming files cannot fix a folder

        # Title: series cards show the parsed series + file count; a
        # numbered movie card announces its siblings.
        if multi:
            series = (first.get("parsed") or {}).get("series") or os.path.basename(
                os.path.dirname(first["source"])
            )
            title = f'series "{series}" · {len(rows)} files'
        else:
            title = f"{basename} + {len(sib)} siblings" if numbered else basename
        box = Box(
            ui,
            f"FIX {idx}/{total} · {title}",
            "suspicious" if kind == "suspicious" else "no hit",
        )

        # First body line: the episode tokens mnamer parsed, or the
        # movie verdict.
        if multi:

            def se(r):
                p = r.get("parsed") or {}
                s, e = p.get("season"), p.get("episode")
                if s is not None and e is not None:
                    return f"S{s:02d}E{e:02d}"
                if e is not None:
                    return f"S—E{e:02d}"  # bare-number file: season unknown
                if s is not None:
                    return f"S{s:02d}E—"
                return None

            shown = [t for t in (se(r) for r in rows) if t]
            head = " · ".join(shown[:4])
            if len(shown) > 4:
                head += f" {ui.g['ell']} {len(shown) - 4} more"
            box.plain(ui.clean(head), ui.dim, indent="")
            unnamed = [os.path.basename(r["source"]) for r in rows if se(r) is None]
            if unnamed:
                box.plain("no episode number: " + ", ".join(unnamed), ui.dim)
        elif mk == "movie":
            box.plain("mnamer sees: movie (no S01E01 in the name)", ui.dim, indent="")
        if all_crashed:
            # No id or pick can ever work on these files (every mnamer call
            # on them crashes) — say why, and the one thing that helps.
            box.plain(
                ui.g["collision"] + " mnamer 2.6.0 crashed on this name: its"
                " parser read part of the path as a language code it doesn't"
                " know (upstream bug)",
                ui.amber, indent="",
            )
            if any(m["row"].get("crash_folder") for m in members):
                box.plain(
                    "the folder name alone triggers it — rename the folder"
                    " and run again (n cannot fix this)",
                    ui.dim, indent="",
                )
            elif numbered or seasonless:
                box.plain(
                    "n renames these files to SxxExx names mnamer can read",
                    ui.dim, indent="",
                )
            else:
                box.plain(
                    "no id or pick can work on it — rename the file (change"
                    " the words after the title) and run again",
                    ui.dim, indent="",
                )
        # Suspicious members, grouped by the show mnamer matched — a
        # series card can carry dozens, and two different matched titles
        # on one card is itself the most important thing to see.
        groups = {}
        for m in members:
            if m["card_kind"] != "suspicious":
                continue
            mtitle, _ = matched_title(m["row"], roots)
            label = mtitle or m["row"]["destination"] or "?"
            entry = groups.setdefault(label, [0, []])
            entry[0] += 1
            for why in m["row"]["suspect"]:
                if why not in entry[1]:
                    entry[1].append(why)
        for label, (count, reasons) in groups.items():
            box.plain(
                ui.g["collision"] + " mnamer matched: " + label
                + (f"  ({count} files)" if count > 1 else ""),
                ui.amber, indent="",
            )
            if reasons:
                box.plain("flagged: " + " · ".join(reasons), ui.dim)
        named = [r for r in rows if r.get("status") == "matched"]
        if named and not can_keep:
            # Only reachable after `n` re-rendered the card: review never
            # bulk-imports, so a name match moves nothing by itself here.
            box.plain(
                f"{len(named)} file(s) carry a name match — review never"
                " imports those: pick a show to pin and move them, or run"
                " overview",
                ui.dim, indent="",
            )
        if guesses:
            if multi:
                box.plain(
                    f"g) guess: {len(guesses)} files (unverified)",
                    ui.amber, indent="",
                )
            else:
                box.plain(
                    "g) guess: " + ui.clean(lib_rel(guesses[0], roots))
                    + "  [unverified]",
                    ui.amber, indent="",
                )

        # Research before flush: the tty-only spinner prints ahead of the
        # frame and erases itself, so piped/harness output never sees it.
        cands, failed = [], False
        if not all_crashed:  # research is moot for files mnamer cannot parse
            if sys.stdout.isatty():
                print(ui.dim("searching providers …"), end="", flush=True)
            q = suspicious_queries(basename)
            cands, failed = search_candidates(
                q, mk, lane["episode_api"], tvmaze_fallback=(mk == "series"),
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
                # fmt_cand indents for the old free-standing list; the card
                # rows all share Box.plain's indent.
                box.plain(
                    ui.clean(fmt_cand(i, c)).lstrip(),
                    ui.green if c["score"] >= 0.8 else ui.amber,
                )
        elif not all_crashed:
            box.plain(ui.clean("(no research hits — i) type an id)"), ui.dim)

        keys = []
        if numbered:
            keys.append(f"n) number these {len(sources) + len(sib)} files as episodes")
        elif seasonless:
            keys.append(f"n) number these {len(sl_rows)} files as episodes")
        if kind == "suspicious" and can_keep:
            keys.append("k) keep mnamer's match")
        if not all_crashed:
            keys.append("i) type an id" + (" (movies only)" if mk == "movie" else ""))
        keys.append("q) leave the rest")
        box.plain("   ".join(keys), ui.dim)
        box.flush()

        def try_pick(directive, label):
            """Preview the directive over ALL member sources; on success
            return the pick (covered rows marked consumed), else print the
            real failure reason and return None."""
            outs = preview_directive(mnamer, lane["config"], sources, directive)
            fits = [o for o in outs if o["dest"]]
            crashed_rows = [o for o in outs if o["status"] == "crashed"]
            if crashed_rows and not fits:
                print(ui.red(
                    f"   [{ui.g['fail']}] mnamer crashed parsing"
                    f" {os.path.basename(crashed_rows[0]['source'])}"
                    " (upstream parse bug) — answer n to rename it,"
                    " or pick again"
                ))
                return None
            if not fits:
                why = explain_failure(lane, directive, outs) or _row_why(outs[0])
                print(ui.red(
                    f"   [{ui.g['fail']}] {directive[0]}={directive[1]}: "
                    f"{ui.clean(why)} — pick again"
                ))
                return None
            for row_r, o in zip(rows, outs):
                if o["dest"]:
                    row_r["consumed"] = True
                else:
                    why = (
                        _row_why(o)
                        if o["status"] == "crashed"
                        else explain_failure(lane, directive, [o]) or _row_why(o)
                    )
                    print(ui.red(
                        f"   [{ui.g['fail']}] {os.path.basename(o['source'])}: "
                        f"{ui.clean(why)}"
                    ))
            dests = [o["dest"] for o in fits]
            common = (
                os.path.commonpath(dests)
                if len(dests) > 1
                else os.path.dirname(dests[0])
            )
            print(ui.green(
                f"   [{ui.g['ok']}] {len(fits)} file(s) -> "
                f"{ui.clean(lib_rel(common, roots))}"
            ))
            return {
                "sources": [o["source"] for o in fits],
                "guess": False,
                "cand": None,
                "label": label,
                "directive": directive,
            }

        opts = []
        if cands:
            opts.append(f"1-{len(cands)} = use match")
        if numbered or seasonless:
            opts.append("n = number")
        if kind == "suspicious" and can_keep:
            opts.append("k = keep")
        if guesses:
            opts.append("g = guess")
        opts.append("Enter = leave in lane")
        question = "pick [" + " · ".join(opts) + "]"
        short_opts = []
        if cands:
            short_opts.append(f"1-{len(cands)}")
        if numbered or seasonless:
            short_opts.append("n")
        if kind == "suspicious" and can_keep:
            short_opts.append("k")
        if guesses:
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
                    print(ui.red(
                        f"   [{ui.g['fail']} id-resolve] {basename}: {exc}"
                    ))
                    continue
                pick = try_pick(
                    directive, f"{cand['title']} ({cand['year'] or '?'})"
                )
                if pick:
                    pick["cand"] = cand
                    return ("pick", pick)
                continue
            if guesses and ans == "g":
                gsources = [m["row"]["source"] for m in members if m["guess"]]
                if len(gsources) == 1:
                    print(ui.green(
                        f"   [{ui.g['ok']}] will move to "
                        f"{ui.clean(lib_rel(guesses[0], roots))}  [unverified]"
                    ))
                else:
                    print(ui.green(
                        f"   [{ui.g['ok']}] {len(gsources)} file(s) -> guessed"
                        " names  [unverified]"
                    ))
                for m in members:
                    if m["guess"]:
                        m["row"]["consumed"] = True
                return ("pick", {
                    "sources": gsources,
                    "guess": True,
                    "cand": None,
                    "label": "filename guess",
                    "directive": None,
                })
            if ans == "i":
                while True:
                    raw = _ask(ui.bold("  id (e.g. 84261, tvdb-450094): "))
                    if raw is None:
                        return ("quit", None)
                    if not raw:
                        break  # empty id: back to the card prompt
                    parsed_id = parse_manual_id(raw, mk, lane["episode_api"])
                    if parsed_id[0] is None:
                        hint = parsed_id[1]
                        if numbered or seasonless:
                            hint += " — or answer n to number the files"
                        print(ui.red(f"   [{ui.g['fail']}] {hint}"))
                        continue
                    directive = parsed_id
                    print(ui.dim(f"   read as {directive[0]} {directive[1]}"))
                    pick = try_pick(
                        directive, f"typed {directive[0]}={directive[1]}"
                    )
                    if pick:
                        return ("pick", pick)
                continue
            if (numbered or seasonless) and ans == "n":
                if numbered:
                    pairs = renumber_group(sources + sib, ui)
                else:
                    pairs = renumber_episodes(sl_rows, ui)
                if not pairs:
                    continue
                old2new = dict(pairs)
                new_sources = [new for _old, new in pairs]
                # Re-read the renamed files: with real SxxExx names mnamer
                # now places each episode exactly.
                re_out = run_mnamer_test(mnamer, lane["config"], new_sources)
                fresh, _t = parse_mnamer_output(re_out)
                fill_sources(fresh, lane["dir"])
                if not fresh or any(media_kind(f) == "movie" for f in fresh):
                    # Nothing is dropped: every affected row keeps its own
                    # card and its leftover count, pointing at the new name.
                    for r in [*rows, *num_pool]:
                        if r.get("source") in old2new:
                            r["source"] = old2new[r["source"]]
                            r.pop("num_siblings", None)  # old-name siblings
                    if mnamer_crashed(re_out):
                        why = "mnamer still crashes on these names"
                        folder = (
                            os.path.dirname(new_sources[0]) if new_sources else ""
                        )
                        if folder and folder_triggers_crash(mnamer, folder):
                            why += (
                                " — the folder name alone triggers it"
                                f" ({os.path.basename(folder)}); rename the folder"
                            )
                        else:
                            why += " — rename them by hand"
                    else:
                        why = "mnamer still sees movie-typed files"
                    print(ui.red(f"   [{ui.g['fail']}] {why} — left in the lane"))
                    return ("leave", None)
                # Every renamed row goes back on the card as a decision.
                # mnamer's own name match is shown, never trusted blindly:
                # its search falls through to unrelated near-homographs
                # ("Yakari.S01E02" -> "Màkari"), which no title similarity
                # can tell apart. `k` accepts the match, a candidate or
                # typed id pins the right show.
                for f in fresh:
                    if f["status"] == "matched":
                        f["suspect"] = flag_suspicious(f, roots) or [
                            "name match after renumbering — confirm the show"
                        ]
                handled = {old for old, _new in pairs}
                untouched = [
                    os.path.basename(r["source"])
                    for r in rows
                    if r["source"] not in handled
                    and id(r) not in {id(x) for x in sl_rows}
                ]
                if untouched:
                    print(ui.dim(ui.clean(
                        "   left as-is: " + ", ".join(untouched)
                    )))
                # The siblings' own cards are skipped: their files now live
                # (renamed) on THIS card.
                mine = {id(r) for r in rows}
                for other in num_pool:
                    if id(other) not in mine and other.get("source") in old2new:
                        other["drop_card"] = True
                # In place: lane_flow counts leftovers through card["members"].
                members[:] = (
                    [
                        {
                            "row": f,
                            "card_kind": (
                                "suspicious" if f["status"] == "matched" else "nohit"
                            ),
                            "guess": None,
                        }
                        for f in fresh
                    ]
                    + [m for m in members if m["row"]["source"] not in handled]
                )
                break  # re-render the card
            if ans == "q":
                return ("quit", None)
            if kind == "suspicious" and can_keep and ans == "k":
                print(ui.green(
                    f"   [{ui.g['ok']}] keeping mnamer's match — rides the bulk"
                ))
                kept = [
                    m["row"] for m in members if m["card_kind"] == "suspicious"
                ]
                for r in kept:
                    r["consumed"] = True
                return ("keep", kept)
            return ("leave", None)  # Enter / anything else: leave in the lane


def lane_flow(lane, mnamer, ui, bulk=True, no_prompt=False, suggest=True):
    """Overview table + fix cards + ONE plan-confirm exec round.

    One flow for every verb: mnamer's own --test pass (safe config) plus
    an always-on guess pass (no_guess=false config) feed ONE framed table
    — CONFIRMED / SUSPICIOUS / GUESSED / UNMATCHED / COLLISION / SKIPPED,
    with card i/n tags on the sections whose rows get cards — then ONE
    framed fix card per decision (a single file, or every episode of one
    series that needs one): mnamer's match flagged by flag_suspicious
    (no_guess guards only zero-hit files), or a no-hit file (its filename
    guess is the card's `g` answer). Cards answer 1-n = researched
    match · g = guess · i = typed id · n = number · k = keep mnamer's
    match · Enter = leave in lane · q = leave the rest; every non-guess
    pick is resolved and --test-previewed at pick time, series picks over
    ALL their files in one call.
    Everything accepted then moves in ONE plan round: overview (bulk=True)
    runs the confirmed rows in one mnamer call over EXPLICIT sources —
    never the lane dir (left-behind card rows must not be swept back in,
    and a target-less mnamer scans the CWD) — plus the picked fixes via
    per-pick mnamer --id-* runs (one run per pick, all its files); review
    (bulk=False) never touches confirmed rows, only picks move.
    no-overwrite guards collisions in every case. --no-prompt: table +
    would-import summary only, nothing moves, no questions. Return codes:
    0 = ran (or nothing to do) · 3 = declined at the final prompt ·
    1 = mnamer failure.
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
    scan_out = run_mnamer_test(mnamer, lane["config"], d)
    safe_recs, total = parse_mnamer_output(scan_out)
    fill_sources(safe_recs, d)
    if mnamer_crashed(scan_out):
        # mnamer aborted before processing anything (upstream parse bug,
        # see mnamer_crashed): rescan file-by-file so the crashers cannot
        # hide the rest of the lane, and give each crashing file a card
        # that names the cause. Files mnamer's own ignore list drops never
        # enter the residue — they yield no record either way.
        eprint("   note: mnamer crashed on this lane — rescanning file by file")
        seen = {
            os.path.realpath(r["source"])
            for r in safe_recs
            if r["source"] and os.path.exists(r["source"])
        }
        ignore = lane_ignore(lane["config"])
        residue = sorted(
            p
            for paths in crawl_media(d).values()
            for p in paths
            if os.path.realpath(p) not in seen
            and not is_ignored(os.path.abspath(p), ignore)
        )
        crashed = []
        for p in residue:
            out1 = run_mnamer_test(mnamer, lane["config"], p)
            recs1, _t1 = parse_mnamer_output(out1)
            if recs1:
                fill_sources(recs1, d)
                safe_recs += recs1
            else:
                rec = _crash_record(p)
                safe_recs.append(rec)
                crashed.append(rec)
        if crashed:
            # One transient probe per folder tells a folder-name trigger
            # (renaming the files cannot fix that) from file names.
            folder_hit = next(
                (
                    fd
                    for fd in sorted({
                        os.path.dirname(r["source"]) for r in crashed
                    })
                    if folder_triggers_crash(mnamer, fd)
                ),
                None,
            )
            for r in crashed:
                r["crash_folder"] = folder_hit
            eprint(
                f"   note: mnamer 2.6.0 crashed parsing {len(crashed)}"
                " file name(s) — each gets a card"
            )
            if folder_hit:
                eprint(
                    "   note: the FOLDER name alone triggers the crash"
                    f" ({folder_hit}) — rename the folder"
                )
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

    # Decision cards: episodes of one series share ONE card (one id, one
    # preview, one mnamer run); movie rows stay one-per-file.
    rows = (
        [("suspicious", r, None) for r in suspicious]
        + [("nohit", r, guess_dest[r["basename"]]) for r in guessed]
        + [("nohit", r, None) for r in unmatched_rest]
        + [("nohit", r, None) for r in skipped_rest]
    )
    cards = group_cards(rows, d)
    total_cards = len(cards)

    # Numbering pool: movie-typed no-hit rows with a trailing number in
    # the name ("Yakari 01.mkv" class) — the card's `n` answer renumbers
    # them (plus same-stem siblings in the same directory) into SxxExx
    # episode names.
    num_pool = []
    for kind_r, r, _g in rows:
        if kind_r != "nohit" or media_kind(r) != "movie":
            continue
        stem = numbered_stem(r["source"])
        if not stem:
            continue
        r["num_stem"] = (os.path.dirname(r["source"]), stem.lower())
        num_pool.append(r)
    for r in num_pool:
        r["num_siblings"] = [
            o["source"]
            for o in num_pool
            if o is not r and o["num_stem"] == r["num_stem"]
        ]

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

    box = Box(ui, f"{lane['name'].upper()} · {d}", before)

    # Section tags show CARD indices — sections' rows can share one
    # series card, so map each row to its card number first.
    row_card_no = {}
    for ci, card in enumerate(cards, 1):
        for m in card["members"]:
            row_card_no[id(m["row"])] = ci

    def card_tag_for(row_list):
        nos = sorted({row_card_no[id(r)] for r in row_list if id(r) in row_card_no})
        if not nos or not total_cards:
            return None
        rng = str(nos[0]) if len(nos) == 1 else f"{nos[0]}–{nos[-1]}"
        return f"{'card' if len(nos) == 1 else 'cards'} {rng}/{total_cards}"

    tag_susp = card_tag_for(suspicious)
    tag_guess = card_tag_for(guessed)
    tag_unm = card_tag_for(unmatched_rest)
    tag_skip = card_tag_for(skipped_rest)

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
        # Cards can hold a whole series — "to pick" stays a FILE count.
        card_files = sum(len(c["members"]) for c in cards)
        if card_files:
            parts.append(
                f"{card_files} to pick"
                + ("" if card_files == total_cards else f" ({total_cards} cards)")
            )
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
    for i, card in enumerate(cards, 1):
        if all(m["row"].get("drop_card") for m in card["members"]):
            continue  # its files were renumbered into another card
        res, payload = fix_card(
            lane, mnamer, ui, card, i, total_cards,
            can_keep=bulk, num_pool=num_pool,
        )
        if res == "pick":
            picks.append(payload)
        elif res == "keep":
            keeps.extend(payload)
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

    n_pick_files = sum(len(p["sources"]) for p in picks)
    plan_box = Box(ui, "IMPORT PLAN", len(plan_rows) + n_pick_files)
    if plan_rows:
        plan_box.section(
            "confirmed", ui.green, f"{len(plan_rows)} confirmed — as listed above"
        )
    if picks:
        plan_box.section("pick", ui.amber, f"{len(picks)} fixed by you")
        for p in picks:
            if len(p["sources"]) > 1:
                plan_box.sub(f"{p['label']} · {len(p['sources'])} files", ui.amber)
            else:
                plan_box.sub(
                    f"{os.path.basename(p['sources'][0])} ← {p['label']}", ui.amber
                )
    # Files a decision still covers: neither picked, kept, nor swept away
    # by a renumber (drop_card rows live under their new names elsewhere).
    left = sum(
        1
        for c in cards
        for m in c["members"]
        if not m["row"].get("drop_card") and not m["row"].get("consumed")
    )
    if left:
        plan_box.section("nomatch", ui.dim, f"{left} left in the lane")
    plan_box.flush()

    n = len(plan_rows) + n_pick_files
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
    ok_files, total_files = run_picks(lane, mnamer, picks, ui)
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
            f"done: {ok_files}/{total_files} applied — leftovers stay in"
            " the lane; re-run overview for the rest"
        )
    return 1 if (rc_bulk or ok_files < total_files) else 0


def run_picks(lane, mnamer, picks, ui):
    """Execute picks without asking. Returns (ok_files, total_files).

    Card picks carry a directive resolved + previewed at pick time
    (fix_card) — the previewed move IS the executed one: ONE mnamer run
    per pick over ALL its sources. The bare-candidate branch stays as the
    fallback and resolves here. mnamer exits 0 even for skipped files, so
    success is measured on disk: a source that still exists did not move."""
    ok = 0
    total = 0
    for p in picks:
        sources = p["sources"]
        total += len(sources)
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
                *sources,
            ]
        elif p["guess"]:
            argv = [
                mnamer,
                "--config-path",
                lane["guess_config"],
                "--no-style",
                "--",
                *sources,
            ]
        else:
            c = p["cand"]
            # One resolver for every provider shape (tmdb movie, tmdb-tv
            # series, tvmaze direct/tvdb) — the review table can carry
            # tvmaze candidates since the second-opinion research.
            try:
                flag, prov_id = pick_directive(c, lane)
            except Exception as exc:
                print(ui.red(
                    f"   [{ui.g['fail']} id-resolve]"
                    f" {os.path.basename(sources[0])} (+{len(sources) - 1} more):"
                    f" {exc}"
                ))
                continue
            argv = [
                mnamer,
                "--config-path",
                lane["config"],
                "--no-style",
                flag,
                str(prov_id),
                "--",
                *sources,
            ]
        proc = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=max(900, 60 * len(sources)),
        )
        moved = [s for s in sources if not os.path.exists(s)]
        ok += len(moved)
        if moved:
            print(ui.green(
                f"   [{ui.g['ok']}] {p['label']}: {len(moved)}/{len(sources)} moved"
            ))
        for s in sources:
            if s not in moved:
                print(ui.red(
                    f"   [{ui.g['fail']}] {os.path.basename(s)}: did not move"
                ))
        if len(moved) < len(sources) and mnamer_crashed(proc.stdout):
            print(ui.red(
                "   [✗] mnamer crashed parsing one of these files (upstream"
                " parse bug) — see the card's note on renaming"
            ))
    return ok, total


def main():
    ap = argparse.ArgumentParser(
        prog="mnamer-tools",
        description="Lane overview table + one fix card per decision (a"
        " single file or every episode of one series; 1-n researched"
        " match, g = filename guess, i = typed id, n = number files,"
        " k = keep mnamer's match, Enter = leave in lane, q = leave the"
        " rest), executed through mnamer --id-* directives and — overview"
        " mode — one bulk import of the confirmed rows (the script itself"
        " only renames, via the card's n answer, inside the lane).",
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
