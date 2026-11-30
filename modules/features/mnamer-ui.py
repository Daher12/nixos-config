# mnamer-ui — shared boxed-tree terminal presentation layer.
#
# Carried over verbatim from the former mnamer-review.py (style A, 2026-11-22):
# framed box, tree rows, glyph section headers, ANSI colors on terminals.
# Colors auto-off when piped (isatty) or NO_COLOR is set; --ascii swaps the
# whole glyph set for a pure-ASCII fallback.

import os
import re
import shutil
import sys

try:
    import readline  # arrow keys + history in interactive prompts
except ImportError:  # nix-media's python3 ships readline; pipes never load it
    readline = None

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
