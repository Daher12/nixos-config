"""Canned TVMaze answers for media_provider._http_json, plus a real capture."""
import re

import media_provider

YAKARI = {"id": 74191, "name": "Yakari", "premiered": "2005-01-01", "ended": "2017-01-01"}
YAKARI_1983 = {"id": 80960, "name": "Yakari", "premiered": "1983-09-05", "ended": None}
SEASON_SIZES = {1: 1, 2: 26, 3: 26, 4: 26, 5: 26}
EPISODES = [
    {"season": s, "number": n, "name": f"Title {s}x{n:02d}"}
    for s, count in SEASON_SIZES.items()
    for n in range(1, count + 1)
]
CALLS = []


def fake_http(url, params=None, headers=None, timeout=10):
    CALLS.append(url)
    if url.endswith("/search/shows"):
        return [{"score": 5, "show": YAKARI}, {"score": 3, "show": YAKARI_1983}]
    m = re.fullmatch(r".*/shows/(\d+)(/episodes)?", url)
    if m.group(2):
        return EPISODES if int(m.group(1)) == 74191 else None
    return YAKARI if int(m.group(1)) == 74191 else None


def fake_http_down(*args, **kwargs):
    raise media_provider.ProviderError("Network error")


# Real `mnamer --test --batch --verbose --no-style` capture (2.7.2, 2026-11-30).
# The second record is the no_guess=false variant: "no matches found" is
# followed by a GUESS "moving to" — it must stay unmatched (rule F4).
CAPTURE = """Starting mnamer

Processing Episode "Breaking.Bad.S02E03.mkv" (0.00B)
/tmp/mp/Breaking.Bad.S02E03.mkv
using tvmaze

search parameters
 - container = .mkv
 - series = Breaking Bad
 - season = 2
 - episode = 3
 - date = None
 - extension = .mkv

moving to /tmp/mp/Breaking Bad - S02E03 - Bit by a Dead Bee.mkv

Processing Movie "Some Movie 2019.mkv" (0.00B)
/tmp/mp/Some Movie 2019.mkv
using tmdb

search parameters
 - container = .mkv
 - name = Some Movie
 - year = 2019
 - extension = .mkv

no matches found
moving to /tmp/mp/Some Movie (2019).mkv

2 out of 2 files processed successfully
"""
