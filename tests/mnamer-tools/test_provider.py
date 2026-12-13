import http.client
import unittest
import urllib.error
from unittest import mock

import _harness  # noqa: F401
import canned_tvmaze
import media_provider


class _Response:
    def __init__(self, payload):
        self.payload = payload

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        return False

    def read(self):
        return self.payload


class TestProvider(unittest.TestCase):
    def setUp(self):
        media_provider._EPISODE_CACHE.clear()
        canned_tvmaze.CALLS.clear()

    def test_m1_search(self):
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http):
            res = media_provider.search_show("Yakari", limit=3)
        self.assertEqual(len(res), 2)
        self.assertEqual(res[0], {"id": "74191", "name": "Yakari", "year": "2005", "provider": "tvmaze"})
        self.assertEqual(res[1]["id"], "80960")

    def test_m2_yakari_counts(self):
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http):
            show = media_provider.get_show("74191")
        self.assertEqual(show["name"], "Yakari")
        self.assertEqual(show["seasons"], {1: 1, 2: 26, 3: 26, 4: 26, 5: 26})

    def test_m3_episode_keys(self):
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http):
            eps = media_provider.get_episodes("74191")
        self.assertEqual(eps[(1, 1)], "Title 1x01")
        self.assertEqual(eps[(2, 26)], "Title 2x26")
        self.assertEqual(len(eps), 105)

    def test_m4_unknown_id_none(self):
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http):
            self.assertIsNone(media_provider.get_show("999999"))

    def test_m5_tvdb_raises(self):
        with self.assertRaises(media_provider.ProviderError):
            media_provider.get_show("tvdb-84458")

    def test_m6_episode_cache_fetches_once(self):
        with mock.patch("media_provider._http_json", canned_tvmaze.fake_http):
            media_provider.get_show("74191")
            media_provider.get_episodes("74191")
        ep_calls = [u for u in canned_tvmaze.CALLS if u.endswith("/episodes")]
        self.assertEqual(len(ep_calls), 1)

    def test_m7_invalid_json_is_provider_error(self):
        with mock.patch(
            "media_provider.urllib.request.urlopen",
            return_value=_Response(b"<html>not json</html>"),
        ):
            with self.assertRaises(media_provider.ProviderError):
                media_provider._http_json("https://api.tvmaze.com/x")

    def test_m8_retries_rate_limit(self):
        rate_limited = urllib.error.HTTPError(
            "https://api.tvmaze.com/x", 429, "Too Many Requests", {"Retry-After": "0"}, None
        )
        with mock.patch(
            "media_provider.urllib.request.urlopen",
            side_effect=[rate_limited, _Response(b'{"ok": true}')],
        ) as urlopen, mock.patch("media_provider.time.sleep") as sleep:
            self.assertEqual(media_provider._http_json("https://api.tvmaze.com/x"), {"ok": True})
        self.assertEqual(urlopen.call_count, 2)
        sleep.assert_called_once_with(0.0)

    def test_m9_404_returns_none(self):
        missing = urllib.error.HTTPError(
            "https://api.tvmaze.com/x", 404, "Not Found", {}, None
        )
        with mock.patch(
            "media_provider.urllib.request.urlopen", side_effect=missing
        ):
            self.assertIsNone(media_provider._http_json("https://api.tvmaze.com/x"))

    def test_m10_show_and_episodes_in_one_request(self):
        embedded = dict(canned_tvmaze.YAKARI, _embedded={"episodes": canned_tvmaze.EPISODES})
        asked = []

        def http(url, params=None, headers=None, timeout=10):
            canned_tvmaze.CALLS.append(url)
            asked.append(params)
            return embedded

        with mock.patch("media_provider._http_json", http):
            show = media_provider.get_show("74191")
            eps = media_provider.get_episodes("74191")
        self.assertEqual(show["seasons"], {1: 1, 2: 26, 3: 26, 4: 26, 5: 26})
        self.assertEqual(len(eps), 105)
        self.assertEqual(canned_tvmaze.CALLS, ["https://api.tvmaze.com/shows/74191"])
        self.assertEqual(asked, [{"embed": "episodes"}])

    def test_m11_incomplete_read_is_retried_then_reported(self):
        cut = http.client.IncompleteRead(b"partial")
        with mock.patch(
            "media_provider.urllib.request.urlopen", side_effect=[cut, _Response(b'{"ok": true}')]
        ) as urlopen, mock.patch("media_provider.time.sleep"):
            self.assertEqual(media_provider._http_json("https://api.tvmaze.com/x"), {"ok": True})
        self.assertEqual(urlopen.call_count, 2)
        with mock.patch(
            "media_provider.urllib.request.urlopen", side_effect=cut
        ), mock.patch("media_provider.time.sleep") as sleep:
            with self.assertRaises(media_provider.ProviderError):
                media_provider._http_json("https://api.tvmaze.com/x")
        self.assertEqual(sleep.call_count, media_provider._MAX_ATTEMPTS - 1)

    def test_m12_empty_embed_falls_back_and_is_not_cached(self):
        for embedded in (None, []):
            show_json = dict(canned_tvmaze.YAKARI)
            if embedded is not None:
                show_json["_embedded"] = {"episodes": embedded}
            media_provider._EPISODE_CACHE.clear()
            with mock.patch(
                "media_provider._http_json",
                side_effect=lambda url, _show=show_json, **_kw: (
                    _show if url.endswith("/74191") else []
                ),
            ) as http:
                self.assertEqual(media_provider.get_show("74191")["seasons"], {})
                self.assertEqual(media_provider.get_episodes("74191"), {})
            # Nothing embedded was trusted and nothing empty was cached: the
            # plain list is asked for again.
            self.assertEqual(
                [c.args[0].rsplit("/", 1)[-1] for c in http.call_args_list],
                ["74191", "episodes", "episodes"],
            )
            self.assertEqual(media_provider._EPISODE_CACHE, {})
