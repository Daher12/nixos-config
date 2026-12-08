"""Battery for home/cnl2.py: crypto vectors, parsing, and the live service.

Both subprocess tests spawn the script itself (direct-bind and
socket-activated via LISTEN_FDS) on an ephemeral port with the idle
watchdog set to 2s, and exercise the real HTTP surface.
"""
import _harness  # noqa: F401  (sys.path setup)
import base64
import json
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


class TestDecrypt(unittest.TestCase):
    @unittest.skipUnless(cnl2.OPENSSL, "openssl not on PATH")
    def test_wiki_vector(self):
        text = cnl2.decrypt(JK, WIKI_CRYPTED)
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

    def test_plain_text_fallback(self):
        self.assertEqual(cnl2.extract_urls("just some text"), ["just some text"])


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
    # unit on yoga — children would otherwise inherit it.
    env["XDG_RUNTIME_DIR"] = tempfile.mkdtemp(prefix="cnl2-test-xdg-")
    env["INVOCATION_ID"] = ""
    env.update(
        {
            "CNL2_PORT": str(port),
            "CNL2_IDLE_TIMEOUT": "2",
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
        for _ in range(50):
            try:
                with socket.create_connection(("127.0.0.1", cls.port), 0.2):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            raise AssertionError("service did not start listening")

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
            headers={"Referer": "https://page.example/folder/123"},
        )
        self.assertEqual(status, 200)
        self.assertNotIn("Access-Control-Allow-Origin", headers)
        # JD-style success page closes the hoster's submit tab.
        self.assertIn("window.close()", body.decode())

        status, _, body = _request(self.port, "/last")
        self.assertEqual(status, 200)
        self.assertIn(WIKI_URL, body.decode())

        _, _, js = _request(self.port, "/jdcheck.js")
        self.assertTrue(js.decode().startswith("jdownloader=true;"))

        status, _, body = _request(self.port, "/last.json")
        meta = json.loads(body)
        self.assertEqual(meta["urls"], [WIKI_URL])
        self.assertEqual(meta["password"], "testpw")

        # Plain CNL (urls field).
        status, _, _ = self._post("/flash/add", {"urls": URLS})
        self.assertEqual(status, 200)
        self.assertIn("http://example.com/two", _request(self.port, "/last")[2].decode())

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

        # OPTIONS is unsupported — upstream (pyLoad/JD) has no CORS and no
        # preflight handling either; must be 501 AND leave a log line now.
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/flash/addcrypted2", method="OPTIONS"
        )
        try:
            urllib.request.urlopen(req, timeout=5)
            raise AssertionError("OPTIONS unexpectedly succeeded")
        except urllib.error.HTTPError as err:
            self.assertEqual(err.code, 501)

        # Idle watchdog: clean exit inside ~2s + margin.
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and self.proc.poll() is None:
            time.sleep(0.2)
        self.assertIsNotNone(self.proc.poll(), "service did not idle-exit")
        self.assertEqual(self.proc.returncode, 0)
        log = self.proc.stdout.read().decode()
        self.assertIn("idle for 2s", log)
        # Every request is visible at INFO now, with its page origin where
        # present — "did the click reach us?" is a journal read (the
        # 2026-12-08 Brave permission hunt).
        self.assertIn('"GET /jdcheck.js HTTP/1.1" 200', log)
        self.assertIn('"POST /flash/addcrypted2 HTTP/1.1" 200', log)
        self.assertIn('"GET /last HTTP/1.1" 200', log)
        self.assertIn("page.example", log)  # Referer of the wiki-vector POST
        self.assertIn('"OPTIONS /flash/addcrypted2 HTTP/1.1" 501', log)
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

        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and self.proc.poll() is None:
            time.sleep(0.2)
        self.assertIsNotNone(self.proc.poll(), "service did not idle-exit")
        self.assertEqual(self.proc.returncode, 0)
        self.assertIn("inherited socket", self.proc.stdout.read().decode())


if __name__ == "__main__":
    unittest.main()
