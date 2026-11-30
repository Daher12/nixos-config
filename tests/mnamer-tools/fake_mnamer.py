"""In-process stand-in for the mnamer binary (replaces subprocess.run).

With --test: renders the real 2.7.2 per-file block for every target that
follows --no-style (a directory target expands to its mask files), verdict
per basename: "matched" | "unmatched" | "collision" | "crash". Without
--test it is the real move: mode "move" (shutil.move), "SKIP" (exit 0,
nothing moved) or "TRUNCATE" (moved, wrong size).
"""
import os
import shutil
import subprocess

MASK = ("mkv", "mp4", "m4v", "avi", "ts", "wmv", "srt", "ass", "ssa", "sub", "idx")


def _targets(argv):
    files = []
    for t in argv[argv.index("--no-style") + 1 :]:
        if os.path.isdir(t):
            for root, _dirs, names in os.walk(t):
                files += [
                    os.path.join(root, n)
                    for n in sorted(names)
                    if n.rsplit(".", 1)[-1].lower() in MASK
                ]
        else:
            files.append(t)
    return files


def _block(src, verdict, dest_dir):
    name = os.path.basename(src)
    size = os.path.getsize(src) if os.path.exists(src) else 0
    lines = [
        "",
        f'Processing Episode "{name}" ({size}B)',
        src,
        "using tvmaze",
        "",
        "search parameters",
        f" - series = {name}",
        " - season = 1",
        " - episode = 1",
        "",
    ]
    if verdict == "matched":
        lines.append(f"moving to {os.path.join(dest_dir, name)}")
    elif verdict == "collision":
        lines.append("skipping (--no-overwrite)")
    else:
        lines += ["no matches found", "skipping (--no-guess)"]
    return "\n".join(lines) + "\n"


class FakeMnamer:
    def __init__(self, verdicts=None, dest_dir=None, mode="move", empty=False):
        self.verdicts = verdicts or {}
        self.dest_dir = dest_dir
        self.mode = mode
        self.empty = empty  # True: mnamer prints "no media files found"
        self.calls = []

    def __call__(self, argv, **kwargs):
        argv = list(argv)
        self.calls.append((argv, kwargs))
        if "--test" in argv:
            if self.empty:
                return subprocess.CompletedProcess(
                    argv, 0, stdout="no media files found\n", stderr=""
                )
            files = _targets(argv)
            out = ""
            for f in files:
                verdict = self.verdicts.get(os.path.basename(f), "unmatched")
                if verdict == "crash":
                    return subprocess.CompletedProcess(
                        argv, 1, stdout=out + "CRASH REPORT BEGIN\n", stderr=""
                    )
                out += _block(f, verdict, self.dest_dir)
            footer = f"\n{len(files)} out of {len(files)} files processed successfully\n"
            return subprocess.CompletedProcess(argv, 0, stdout=out + footer, stderr="")
        if self.mode == "SKIP":
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")
        for src in _targets(argv):
            os.makedirs(self.dest_dir, exist_ok=True)
            dst = os.path.join(self.dest_dir, os.path.basename(src))
            shutil.move(src, dst)
            if self.mode == "TRUNCATE":
                with open(dst, "r+b") as fh:
                    fh.truncate(1)
        return subprocess.CompletedProcess(argv, 0, stdout="moving to x\nOK!\n", stderr="")
