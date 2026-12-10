# media-provider — swappable episode metadata provider layer.
#
# Both mnamer-tools (picker) and media-doer call ONLY these three functions:
#   - search_show(q, limit=3) -> [{"id": str, "name": str, "year": str|None, "provider": str}]
#   - get_show(id)            -> {"id": str, "name": str, "premiered": str|None, "ended": str|None, "seasons": {int: int}} | None
#   - get_episodes(id)        -> {(season: int, number: int): title: str}
#
# Currently implements TVMaze (keyless, https://api.tvmaze.com, ~20 calls/10 s).
# Designed so TVDb v4 (API key from a sops secret) can slot in later as a
# second implementation selected by id prefix (e.g. "tvdb-84458").

import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request

TVMAZE_BASE = "https://api.tvmaze.com"

_ID_RE = re.compile(r"^(?:(tvdb|tvmaze)-)?(\d+)$", re.I)
_RETRY_STATUS = {408, 429, 500, 502, 503, 504}
_MAX_ATTEMPTS = 3
_RETRY_BASE = 1.0

# Process-wide cache of raw episode lists keyed by normalized show id ("tvmaze:<int>").
_EPISODE_CACHE = {}


class ProviderError(RuntimeError):
    """Raised on network, upstream API, or unsupported-provider failures."""


def _retry_delay(exc, attempt):
    retry_after = exc.headers.get("Retry-After") if exc.headers else None
    if retry_after:
        try:
            return min(float(retry_after), 30.0)
        except ValueError:
            pass
    return min(_RETRY_BASE * (2**attempt), 10.0)


def _http_json(url, params=None, headers=None, timeout=10):
    if params:
        url = url + "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers=headers or {})
    for attempt in range(_MAX_ATTEMPTS):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", "replace")
            try:
                return json.loads(raw)
            except json.JSONDecodeError as exc:
                raise ProviderError(f"Invalid JSON from {url}: {exc}") from exc
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            if exc.code in _RETRY_STATUS and attempt + 1 < _MAX_ATTEMPTS:
                time.sleep(_retry_delay(exc, attempt))
                continue
            raise ProviderError(f"HTTP {exc.code} from {url}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            if attempt + 1 < _MAX_ATTEMPTS:
                time.sleep(min(_RETRY_BASE * (2**attempt), 10.0))
                continue
            raise ProviderError(f"Network error for {url}: {exc}") from exc
    raise ProviderError(f"Retries exhausted for {url}")


def _split(show_id):
    """Parse a show id into (provider, numeric_id).

    Accepts bare digits (defaults to "tvmaze") or "<provider>-<digits>".
    """
    m = _ID_RE.match(str(show_id).strip())
    if not m:
        raise ProviderError(f"Invalid show id: {show_id!r}")
    provider = (m.group(1) or "tvmaze").lower()
    if provider == "tvdb":
        raise ProviderError("TVDb provider is not built yet")
    return provider, int(m.group(2))


def _fetch_tvmaze_episodes(num_id):
    key = f"tvmaze:{num_id}"
    if key not in _EPISODE_CACHE:
        data = _http_json(f"{TVMAZE_BASE}/shows/{num_id}/episodes", params={"specials": "0"})
        _EPISODE_CACHE[key] = data if isinstance(data, list) else []
    return _EPISODE_CACHE[key]


def search_show(query, limit=3):
    """Search TVMaze for shows matching `query`.

    Returns up to `limit` dicts: {"id", "name", "year", "provider"}.
    """
    data = _http_json(f"{TVMAZE_BASE}/search/shows", params={"q": query})
    if not isinstance(data, list):
        return []
    out = []
    for item in data[:limit]:
        show = item.get("show") if isinstance(item, dict) else None
        if not isinstance(show, dict) or show.get("id") is None:
            continue
        premiered = show.get("premiered") or ""
        out.append(
            {
                "id": str(show["id"]),
                "name": show.get("name") or "",
                "year": premiered[:4] if len(premiered) >= 4 else None,
                "provider": "tvmaze",
            }
        )
    return out


def get_show(show_id):
    """Fetch show metadata and per-season episode counts.

    Returns None when the show does not exist (404), otherwise:
    {"id": str, "name": str, "premiered": str|None, "ended": str|None,
     "seasons": {season_num: count}}.
    """
    _provider, num_id = _split(show_id)
    show = _http_json(f"{TVMAZE_BASE}/shows/{num_id}")
    if show is None:
        return None
    episodes = _fetch_tvmaze_episodes(num_id)
    seasons = {}
    for ep in episodes:
        season = ep.get("season")
        number = ep.get("number")
        if isinstance(season, int) and isinstance(number, int):
            seasons[season] = seasons.get(season, 0) + 1
    return {
        "id": str(show.get("id", num_id)),
        "name": show.get("name") or "",
        "premiered": show.get("premiered") or None,
        "ended": show.get("ended") or None,
        "seasons": dict(sorted(seasons.items())),
    }


def get_episodes(show_id):
    """Fetch regular episodes (specials=0) keyed by (season, number) -> title."""
    _provider, num_id = _split(show_id)
    episodes = _fetch_tvmaze_episodes(num_id)
    out = {}
    for ep in episodes:
        season = ep.get("season")
        number = ep.get("number")
        if isinstance(season, int) and isinstance(number, int):
            out[(season, number)] = ep.get("name") or ""
    return out
