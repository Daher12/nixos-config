"""Battery for home/cnl2.py: crypto vectors, parsing, and the live service.

Both subprocess tests spawn the script itself (direct-bind and
socket-activated via LISTEN_FDS) on an ephemeral port with the idle
watchdog set to 2s, and exercise the real HTTP surface.
"""
import _harness  # noqa: F401  (sys.path setup)
import base64
import json
import logging
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from unittest.mock import patch

import cnl2

JK = "function f(){ return '31323334353637383930393837363534';}"
KEY = bytes.fromhex("31323334353637383930393837363534")
WIKI_CRYPTED = (
    "DRurBGEf2ntP7Z0WDkMP8e1ZeK7PswJGeBHCg4zEYXZSE3Qqxsbi5EF1Kosg"
    "kKQ9SL8qOOUAI+eDPFypAtQS9A=="
)
WIKI_URL = "http://rapidshare.com/files/285626259/jDownloader.dmg"
URLS = "http://example.com/one\r\nhttp://example.com/two"
OBFUSCATED_JK = (
    "function f(){var k='';for(var i=0;i<16;i++){"
    "k+=String.fromCharCode(97+(i*7)%16);}return k;}"
)


def openssl_enc(key, iv, data, cipher="aes-128-cbc"):
    return subprocess.run(
        [cnl2.OPENSSL, "enc", f"-{cipher}", "-K", key.hex(),
         "-iv", iv.hex(), "-nopad"],
        input=data, capture_output=True, check=True,
    ).stdout


def zero_pad(data):
    return data + b"\x00" * (-len(data) % 16)


class TestParseJk(unittest.TestCase):
    def test_literal_function(self):
        self.assertEqual(cnl2.parse_jk(JK), KEY)

    def test_bare_hex_string(self):
        self.assertEqual(cnl2.parse_jk(KEY.hex()), KEY)

    def test_short_hex_raises(self):
        with self.assertRaises(ValueError):
            cnl2.parse_jk("function f(){ return 'abcd';}")

    def test_obfuscated_raises(self):
        # charCode arithmetic must NOT be evaluated nor matched by accident.
        with self.assertRaises(ValueError):
            cnl2.parse_jk(OBFUSCATED_JK)

    def test_overlong_hex_raises(self):
        # 33/65 hex chars: a prefix-truncating HEX_RE would silently
        # decrypt with a WRONG key — must fail loudly instead.
        for n in (33, 65):
            with self.assertRaises(ValueError):
                cnl2.parse_jk("return '" + "a" * n + "'")

    def test_boundary_delimited_hex(self):
        # Non-hex neighbors around a key still parse (lookaround boundaries).
        self.assertEqual(cnl2.parse_jk("x" + KEY.hex() + "y"), KEY)


class TestDecrypt(unittest.TestCase):
    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_wiki_vector(self):
        text = cnl2.decrypt(JK, WIKI_CRYPTED)
        self.assertIn(WIKI_URL, text)

    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_unpadded_base64(self):
        # Some sites strip the "=" padding; b64 stays recoverable.
        text = cnl2.decrypt(JK, WIKI_CRYPTED.replace("=", ""))
        self.assertIn(WIKI_URL, text)

    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_zero_padded(self):
        raw = openssl_enc(KEY, KEY, zero_pad(URLS.encode()))
        self.assertEqual(cnl2.decrypt(JK, base64.b64encode(raw).decode()), URLS)

    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_pkcs7_padded(self):
        # openssl's default padding is PKCS#7 (no -nopad).
        raw = subprocess.run(
            [cnl2.OPENSSL, "enc", "-aes-128-cbc", "-K", KEY.hex(),
             "-iv", KEY.hex()],
            input=URLS.encode(), capture_output=True, check=True,
        ).stdout
        self.assertEqual(cnl2.decrypt(JK, base64.b64encode(raw).decode()), URLS)

    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_wrong_key_raises(self):
        # A valid key of the wrong value must 400, never produce clipboard
        # junk (Brave review 2026-12-09: latin-1 decodes anything).
        real = bytes(range(16))
        wrong = bytes(range(16, 32))
        raw = openssl_enc(real, real, zero_pad(URLS.encode()))
        jk_wrong = f"function f(){{ return '{wrong.hex()}';}}"
        with self.assertRaises(ValueError):
            cnl2.decrypt(jk_wrong, base64.b64encode(raw).decode())

    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_aes256(self):
        # 64-hex jk = AES-256, IV = key[:16].
        key = bytes(range(32))
        jk = f"function f(){{ return '{key.hex()}';}}"
        raw = openssl_enc(
            key, key[:16], zero_pad(URLS.encode()), cipher="aes-256-cbc"
        )
        self.assertEqual(
            cnl2.decrypt(jk, base64.b64encode(raw).decode()), URLS
        )

    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_prepended_iv_candidate(self):
        iv = b"0123456789abcdef"
        raw = iv + openssl_enc(KEY, iv, zero_pad(URLS.encode()))
        self.assertEqual(cnl2.decrypt(JK, base64.b64encode(raw).decode()), URLS)

    def test_non_block_size_raises(self):
        with self.assertRaises(ValueError):
            cnl2.decrypt(JK, base64.b64encode(b"123").decode())

    def test_garbage_raises(self):
        with self.assertRaises(ValueError):
            cnl2.decrypt(JK, "!!not-base64!!")


class TestPlainCn(unittest.TestCase):
    def test_literal_percent_is_preserved(self):
        # Regression: no second unquote — %20 inside a URL must survive.
        result = cnl2.make_result(
            {"urls": "https://example.com/a%20b\r\nhttps://example.com/c"}
        )
        self.assertEqual(
            result["urls"],
            ["https://example.com/a%20b", "https://example.com/c"],
        )

    def test_password_and_source(self):
        result = cnl2.make_result(
            {"urls": "https://example.com/a", "passwords": "pw",
             "source": "http://s/"}
        )
        self.assertEqual(result["password"], "pw")
        self.assertEqual(result["source"], "http://s/")

    def test_missing_fields_raise(self):
        with self.assertRaises(ValueError):
            cnl2.make_result({})


class TestExtractUrls(unittest.TestCase):
    def test_dedup_and_order(self):
        self.assertEqual(
            cnl2.extract_urls("http://a/1 http://a/1\nhttp://a/2"),
            ["http://a/1", "http://a/2"],
        )

    def test_control_chars_split(self):
        self.assertEqual(
            cnl2.extract_urls("http://a/1\x00http://a/2"),
            ["http://a/1", "http://a/2"],
        )

    def test_plain_text_rejected(self):
        # Wrong-key junk / hostile urls= must not become "links": non-URL
        # text extracts to [] → make_result raises (400, never clipboard).
        self.assertEqual(cnl2.extract_urls("just some text"), [])
        with self.assertRaises(ValueError):
            cnl2.make_result({"urls": "just some text"})

    def test_magnet_links(self):
        # magnet: URIs have no scheme:// — still real links for JD.
        self.assertEqual(
            cnl2.extract_urls("http://a/1\nmagnet:?xt=urn:btih:XYZ"),
            ["http://a/1", "magnet:?xt=urn:btih:XYZ"],
        )

    def test_scheme_allowlist(self):
        # Any visited page can fire a capture: only link schemes may reach
        # the clipboard — file:, smb:, javascript: etc. are rejected.
        self.assertEqual(
            cnl2.extract_urls("file:///etc/passwd\nsmb://host/share"),
            [],
        )
        with self.assertRaises(ValueError):
            cnl2.make_result({"urls": "javascript://trap"})

    def test_uppercase_scheme(self):
        self.assertEqual(
            cnl2.extract_urls("HTTPS://EXAMPLE.COM/a"),
            ["HTTPS://EXAMPLE.COM/a"],
        )


class TestFormParser(unittest.TestCase):
    def test_reversed_attribute_order(self):
        # Attribute order must not matter (sed one-liners need name= first).
        form = cnl2._FormParser()
        form.feed(
            '<form action="http://127.0.0.1:9666/flash/addcrypted2">'
            f'<input value="{JK}" name="jk">'
            '<input name="crypted" value="AAAA">'
            "</form>"
        )
        self.assertEqual(form.fields["jk"], JK)
        self.assertEqual(form.fields["crypted"], "AAAA")

    def test_textarea(self):
        form = cnl2._FormParser()
        form.feed("<textarea name=\"urls\">http://a/1\r\nhttp://a/2</textarea>")
        self.assertEqual(form.fields["urls"], "http://a/1\r\nhttp://a/2")


class TestMultipart(unittest.TestCase):
    def test_fields(self):
        body = (
            "--BOUND\r\n"
            'Content-Disposition: form-data; name="jk"\r\n\r\n'
            f"{JK}\r\n"
            "--BOUND\r\n"
            'Content-Disposition: form-data; name="crypted"\r\n\r\n'
            "AA+BB==\r\n"
            "--BOUND--\r\n"
        ).encode()
        fields = cnl2.parse_multipart(body, "multipart/form-data; boundary=BOUND")
        self.assertEqual(fields["jk"], JK)
        self.assertEqual(fields["crypted"], "AA+BB==")

    def test_trailing_dashes_preserved(self):
        # Blanket strip(b"\r\n-") ate value-final dashes ("abc-" → "abc",
        # Brave review 2026-12-09).
        body = (
            "--BOUND\r\n"
            'Content-Disposition: form-data; name="passwords"\r\n\r\n'
            "abc--x-\r\n"
            "--BOUND--\r\n"
        ).encode()
        fields = cnl2.parse_multipart(body, "multipart/form-data; boundary=BOUND")
        self.assertEqual(fields["passwords"], "abc--x-")


def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _service_env(port, extra):
    env = os.environ.copy()
    # Isolate state writes: a Dec-6 run leaked the real XDG_RUNTIME_DIR
    # in here and polluted /run/user/<uid>/cnl2 (user-visible /last). Pin
    # it to a throwaway dir. INVOCATION_ID is forced per-case below
    # (TestOoBRestart) because this harness itself runs under a systemd
    # unit on yoga — children would otherwise inherit it. IDLE_TIMEOUT=5
    # (not 2): under `nix flake check` everything runs in parallel and a
    # >2s stall between requests once killed the service mid-flow.
    env["XDG_RUNTIME_DIR"] = tempfile.mkdtemp(prefix="cnl2-test-xdg-")
    env["INVOCATION_ID"] = ""
    env.update(
        {
            "CNL2_PORT": str(port),
            "CNL2_IDLE_TIMEOUT": "5",
            # The full-trace level: keeps every existing log assertion
            # valid. The default INFO surface has its own test below.
            "CNL2_LOG_LEVEL": "debug",
            "CNL2_CLIPBOARD": "none",
            "CNL2_NOTIFY": "0",
            "CNL2_OPENSSL": cnl2.OPENSSL or "openssl",
            "CNL2_LOG_PASSWORD": "0",
        }
    )
    env.update(extra)
    return env


def _request(port, path, method="GET", body=None, headers=None):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}", data=body, method=method,
        headers=headers or {},
    )
    try:
        resp = urllib.request.urlopen(req, timeout=5)
        return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as err:
        return err.code, dict(err.headers), err.read()


class TestService(unittest.TestCase):
    """Direct-bind mode: full HTTP flow, then the idle exit."""

    @classmethod
    def setUpClass(cls):
        if cnl2.OPENSSL is None:
            raise unittest.SkipTest("openssl not on PATH")
        cls.port = _free_port()
        cls.proc = subprocess.Popen(
            [sys.executable, cnl2.__file__],
            env=_service_env(cls.port, {}),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        for _ in range(60):
            if cls.proc.poll() is not None:
                break  # died at startup — report its log below
            try:
                with socket.create_connection(("127.0.0.1", cls.port), 0.2):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            cls.proc.kill()
            raise AssertionError(
                "service did not start listening; log:\n"
                + cls.proc.stdout.read().decode()
            )
        if cls.proc.poll() is not None:
            raise AssertionError(
                "service died at startup; log:\n"
                + cls.proc.stdout.read().decode()
            )

    @classmethod
    def tearDownClass(cls):
        cls.proc.wait(timeout=15)

    def _post(self, path, fields, headers=None):
        data = urllib.parse.urlencode(fields).encode()
        return _request(self.port, path, method="POST", body=data,
                        headers={"Content-Type": "application/x-www-form-urlencoded",
                                 **(headers or {})})

    def test_service_flow(self):
        status, headers, body = self._post(
            "/flash/addcrypted2",
            {"jk": JK, "crypted": WIKI_CRYPTED, "passwords": "testpw",
             "source": "http://hoster.example/"},
            headers={"Referer": "https://page.example/folder/123",
                     "Origin": "https://page.example"},
        )
        self.assertEqual(status, 200)
        # CORS: flash responses echo the requesting Origin (so the helper
        # page can read its success state); nothing else ever will.
        self.assertEqual(headers.get("Access-Control-Allow-Origin"),
                         "https://page.example")
        self.assertEqual(headers.get("Vary"), "Origin")
        # JD-exact body: hoster scripts check for the literal "success".
        self.assertEqual(body.decode(), "success\r\n")

        status, _, body = _request(self.port, "/last")
        self.assertEqual(status, 200)
        self.assertIn(WIKI_URL, body.decode())

        _, _, js = _request(self.port, "/jdcheck.js")
        self.assertTrue(js.decode().startswith("jdownloader=true;"))

        status, _, body = _request(self.port, "/last.json")
        meta = json.loads(body)
        self.assertEqual(meta["urls"], [WIKI_URL])
        self.assertEqual(meta["password"], "testpw")

        # Plain CNL (urls field). record-before-response makes /last
        # current at the 200, but two concurrent captures can still
        # interleave their saves under load — poll instead of racing.
        status, _, _ = self._post("/flash/add", {"urls": URLS})
        self.assertEqual(status, 200)
        deadline = time.monotonic() + 5
        last = _request(self.port, "/last")[2].decode()
        while "http://example.com/two" not in last and time.monotonic() < deadline:
            time.sleep(0.05)
            last = _request(self.port, "/last")[2].decode()
        self.assertIn("http://example.com/two", last)

        # CNL1 DLC container → 501.
        status, _, _ = self._post("/flash/addcrypted", {"crypted": "AAAA"})
        self.assertEqual(status, 501)

        # Obfuscated jk → 400 (no JS eval).
        status, _, _ = self._post("/flash/addcrypted2", {"jk": OBFUSCATED_JK,
                                                         "crypted": "AAAA"})
        self.assertEqual(status, 400)

        # Oversized body → 413 (rejected on Content-Length before read);
        # the unread body means the connection must be closed, not reused.
        status, headers, _ = _request(
            self.port, "/flash/addcrypted2", method="POST", body=b"x",
            headers={"Content-Type": "application/x-www-form-urlencoded",
                     "Content-Length": str(2 * 1024 * 1024)},
        )
        self.assertEqual(status, 413)
        self.assertEqual(headers.get("Connection"), "close")

        # DNS-rebinding guard: foreign Host header → 403, same close.
        status, headers, _ = self._post("/flash/add", {"urls": URLS},
                                        headers={"Host": "evil.example"})
        self.assertEqual(status, 403)
        self.assertEqual(headers.get("Connection"), "close")

        # CORS preflight (the hide.cx handshake, live 2026-12-08): OPTIONS
        # with Origin → 204 with echoed Allow headers; the POST can follow.
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/flash/add",
            method="OPTIONS",
            headers={
                "Origin": "https://page.example",
                "Access-Control-Request-Method": "POST",
                "Access-Control-Request-Headers": "content-type",
            },
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            self.assertEqual(resp.status, 204)
            self.assertEqual(
                resp.headers.get("Access-Control-Allow-Origin"),
                "https://page.example",
            )
            self.assertEqual(
                resp.headers.get("Access-Control-Allow-Headers"), "content-type"
            )
            self.assertIn("Access-Control-Allow-Methods", resp.headers)
            self.assertIn("Access-Control-Max-Age", resp.headers)

        # /last stays CORS-dark even for the same origin: no website may
        # ever read captured links/passwords.
        status, headers, _ = _request(
            self.port, "/last", headers={"Origin": "https://page.example"}
        )
        self.assertEqual(status, 200)
        self.assertNotIn("Access-Control-Allow-Origin", headers)

        # Idle watchdog: clean exit within a generous margin (sandbox load);
        # on a miss, kill + drain so the assertion carries the child's log.
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and self.proc.poll() is None:
            time.sleep(0.2)
        exited_in_time = self.proc.poll() is not None
        if not exited_in_time:
            self.proc.kill()
        log = self.proc.stdout.read().decode()
        self.assertTrue(
            exited_in_time, f"service did not idle-exit within 30s; log:\n{log}"
        )
        self.assertEqual(self.proc.returncode, 0, f"non-zero exit; log:\n{log}")
        self.assertIn("idle for 5s", log)
        # Every request is visible at INFO now, with its page origin where
        # present — "did the click reach us?" is a journal read (the
        # 2026-12-08 Brave permission hunt).
        self.assertIn('"GET /jdcheck.js HTTP/1.1" 200', log)
        self.assertIn('"POST /flash/addcrypted2 HTTP/1.1" 200', log)
        self.assertIn('"GET /last HTTP/1.1" 200', log)
        self.assertIn("page.example", log)  # Referer of the wiki-vector POST
        self.assertIn('"OPTIONS /flash/add HTTP/1.1" 204', log)
        self.assertIn("preflight from https://page.example", log)
        # The 400/403/413 from the flow above must be diagnosable too.
        self.assertIn("400 /flash/addcrypted2", log)
        self.assertIn("fromCharCode", log)
        self.assertIn("413", log)
        self.assertIn("403", log)


class TestOoBRestart(unittest.TestCase):
    """Direct bind with a held port: systemd (INVOCATION_ID) exits 0 as
    'idle' — its own cnl2.socket holds the port — while a manual run stays
    loud with exit 1."""

    def _spawn(self, port, invocation):
        # Force the var per-case ("" = manual): the harness itself runs
        # under a systemd unit on yoga, and _service_env copies os.environ.
        extra = {"INVOCATION_ID": invocation or ""}
        proc = subprocess.Popen(
            [sys.executable, cnl2.__file__],
            env=_service_env(port, extra),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        out = proc.communicate(timeout=10)[0].decode()
        return proc.returncode, out

    def test_held_port(self):
        port = _free_port()
        holder = socket.socket()
        holder.bind(("127.0.0.1", port))
        holder.listen(1)
        try:
            rc, out = self._spawn(port, "qc-test")
            self.assertEqual(rc, 0)
            self.assertIn("already held", out)

            rc, out = self._spawn(port, None)
            self.assertEqual(rc, 1)
            self.assertIn("cannot bind", out)
        finally:
            holder.close()


class TestLogLevelInfo(unittest.TestCase):
    """Default verbosity: exactly one log line per capture, nothing else."""

    @classmethod
    def setUpClass(cls):
        cls.port = _free_port()
        cls.proc = subprocess.Popen(
            [sys.executable, cnl2.__file__],
            env=_service_env(cls.port, {"CNL2_LOG_LEVEL": "info"}),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        for _ in range(60):
            if cls.proc.poll() is not None:
                break
            try:
                with socket.create_connection(("127.0.0.1", cls.port), 0.2):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            cls.proc.kill()
            raise AssertionError("service did not start listening")

    @classmethod
    def tearDownClass(cls):
        cls.proc.wait(timeout=25)

    def test_one_line_per_capture(self):
        data = urllib.parse.urlencode(
            {"urls": URLS, "source": "http://s.example/"}
        ).encode()
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/flash/add",
            data=data,
            method="POST",
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "Origin": "https://page.example",
            },
        )
        resp = urllib.request.urlopen(req, timeout=5)
        self.assertEqual(resp.status, 200)
        self.assertEqual(resp.read().decode(), "success\r\n")

        # Idle exit, then audit the whole log.
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and self.proc.poll() is None:
            time.sleep(0.2)
        exited_in_time = self.proc.poll() is not None
        if not exited_in_time:
            self.proc.kill()
        log = self.proc.stdout.read().decode()
        self.assertTrue(
            exited_in_time, f"service did not idle-exit within 30s; log:\n{log}"
        )
        self.assertEqual(self.proc.returncode, 0, f"non-zero exit; log:\n{log}")
        # The one capture line (clipboard=none is deliberate config → INFO,
        # "(clipboard disabled)"; source is repr-quoted against forgery).
        self.assertIn(
            "captured 2 link(s) from 'http://s.example/' (clipboard disabled)",
            log,
        )
        # And nothing else at INFO: no request lines, no per-URL lines,
        # no banners, no idle-exit line.
        self.assertNotIn("POST /flash/add", log)
        self.assertNotIn("http://example.com/one", log)
        self.assertNotIn("listening on", log)
        self.assertNotIn("idle for 5s", log)
        # INVOCATION_ID is empty here: no journald priority prefixes.
        self.assertNotIn("<6>", log)


class TestSocketActivation(unittest.TestCase):
    """LISTEN_FDS pickup: systemd-style pre-bound fd + cold-start flow."""

    @classmethod
    def setUpClass(cls):
        if cnl2.OPENSSL is None:
            raise unittest.SkipTest("openssl not on PATH")
        cls.port = _free_port()
        listener = socket.socket()
        listener.bind(("127.0.0.1", cls.port))
        listener.listen(8)
        fd = listener.fileno()

        # Mimic systemd exactly: listener at fd 3, LISTEN_PID = child pid.
        # (preexec_fn os.environ mutations do NOT reach the exec env —
        # exec uses Popen's env= — so set both inside an exec wrapper.)
        wrapper = (
            "import os, sys; os.environ['LISTEN_FDS'] = '1'; "
            "os.environ['LISTEN_PID'] = str(os.getpid()); "
            f"os.dup2({fd}, 3); "
            "os.execv(sys.executable, [sys.executable, sys.argv[1]])"
        )
        cls.proc = subprocess.Popen(
            [sys.executable, "-c", wrapper, cnl2.__file__],
            env=_service_env(cls.port, {}),
            pass_fds=(fd,),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        listener.close()  # the child owns the fd now

    @classmethod
    def tearDownClass(cls):
        cls.proc.wait(timeout=15)

    def test_inherited_socket_serves_and_idle_exits(self):
        with socket.create_connection(("127.0.0.1", self.port), 5) as conn:
            conn.sendall(
                f"GET /jdcheck.js HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n"
                "Connection: close\r\n\r\n".encode()
            )
            buf = b""
            while b"jdownloader" not in buf:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                buf += chunk
        self.assertIn("jdownloader=true;", buf.decode())

        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and self.proc.poll() is None:
            time.sleep(0.2)
        exited_in_time = self.proc.poll() is not None
        if not exited_in_time:
            self.proc.kill()
        log = self.proc.stdout.read().decode()
        self.assertTrue(
            exited_in_time, f"service did not idle-exit within 30s; log:\n{log}"
        )
        self.assertEqual(self.proc.returncode, 0, f"non-zero exit; log:\n{log}")
        self.assertIn("inherited socket", log)


class TestJournalFormatter(unittest.TestCase):
    """<N> priority mapping for journald's SyslogLevelPrefix."""

    def test_priorities(self):
        fmt = cnl2.JournalFormatter("%(message)s")
        for level, pri in (
            (logging.DEBUG, 7),
            (logging.INFO, 6),
            (logging.WARNING, 4),
            (logging.ERROR, 3),
        ):
            record = logging.LogRecord("cnl2", level, __file__, 1, "msg", (), None)
            self.assertEqual(fmt.format(record), f"<{pri}>msg")


class TestPasswordLogging(unittest.TestCase):
    """LOG_PASSWORD defaults to hidden and redacts the debug line."""

    def test_default_hidden(self):
        # Module default with CNL2_LOG_PASSWORD unset (flake-check env).
        self.assertFalse(cnl2.LOG_PASSWORD)

    def test_hidden_when_disabled(self):
        result = {"urls": ["http://a/1"], "password": "sekret", "source": "s"}
        with patch.object(cnl2, "LOG_PASSWORD", False), patch.object(
            cnl2, "save_result"
        ), self.assertLogs("cnl2", level="DEBUG") as logs:
            cnl2.record(result)
        joined = "\n".join(logs.output)
        self.assertIn("<hidden>", joined)
        self.assertNotIn("sekret", joined)

    def test_shown_when_enabled(self):
        result = {"urls": ["http://a/1"], "password": "sekret", "source": "s"}
        with patch.object(cnl2, "LOG_PASSWORD", True), patch.object(
            cnl2, "save_result"
        ), self.assertLogs("cnl2", level="DEBUG") as logs:
            cnl2.record(result)
        self.assertIn("sekret", "\n".join(logs.output))


class TestJournalPriorities(unittest.TestCase):
    """INVOCATION_ID set → lines carry <N> journald priorities."""

    def test_prefixed_output(self):
        port = _free_port()
        proc = subprocess.Popen(
            [sys.executable, cnl2.__file__],
            env=_service_env(port, {"INVOCATION_ID": "qc-pri"}),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        try:
            for _ in range(60):
                if proc.poll() is not None:
                    break
                try:
                    with socket.create_connection(("127.0.0.1", port), 0.2):
                        break
                except OSError:
                    time.sleep(0.1)
            else:
                proc.kill()
                raise AssertionError(
                    "service did not start listening; log:\n"
                    + proc.stdout.read().decode()
                )
            if proc.poll() is not None:
                raise AssertionError(
                    "service died at startup; log:\n"
                    + proc.stdout.read().decode()
                )

            data = urllib.parse.urlencode({"urls": URLS}).encode()
            status, _, _ = _request(
                port,
                "/flash/add",
                method="POST",
                body=data,
                headers={"Content-Type": "application/x-www-form-urlencoded"},
            )
            self.assertEqual(status, 200)

            # Bad scheme → 400 WARN → <4>.
            bad = urllib.parse.urlencode({"urls": "file:///etc/passwd"}).encode()
            status, _, _ = _request(
                port,
                "/flash/add",
                method="POST",
                body=bad,
                headers={"Content-Type": "application/x-www-form-urlencoded"},
            )
            self.assertEqual(status, 400)

            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and proc.poll() is None:
                time.sleep(0.2)
            exited = proc.poll() is not None
            if not exited:
                proc.kill()
            log = proc.stdout.read().decode()
            self.assertTrue(exited, f"no idle exit; log:\n{log}")
            self.assertEqual(proc.returncode, 0, f"non-zero exit; log:\n{log}")
            # INFO capture → <6>, WARN 400 → <4>, DEBUG idle-exit → <7>.
            self.assertIn("<6>captured", log)
            self.assertIn("<4>400 /flash/add", log)
            self.assertIn("<7>idle for 5s", log)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
