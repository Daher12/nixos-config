"""Click'n'Load 2 decryptor with a JDownloader-compatible local endpoint.

Two modes:

- systemd socket-activated service (wired by home/cnl2.nix): cnl2.socket
  owns 127.0.0.1:<port> and [::1]:<port>; on the first request this process
  is spawned with the pre-bound fds (LISTEN_FDS), decrypts, copies the links
  to the clipboard and exits after CNL2_IDLE_TIMEOUT idle seconds (exit 0;
  the socket stays up and cold-starts the service again on the next click —
  zero idle RAM, no resident python).
- one-shot CLI: `cnl2-decrypt --html < form.html` (or --jk/--crypted/--urls,
  with --clipboard/--json) — decrypts pasted CNL2 forms without any service.

No JS is ever evaluated: the jk key is extracted by literal-hex regex only;
obfuscated jk variants fail loudly with a 400 (the pyLoad CNL RCE lesson).
AES-128-CBC (IV = key; zero- or PKCS#7-padded payloads; some sites prepend
the IV instead) runs through the openssl binary — stdlib-only python, no
crypto package in the closure. The per-request key is ephemeral and this is
a single-user host, so passing it on openssl's argv is acceptable.
"""

import argparse
import base64
import html
import json
import logging
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from html.parser import HTMLParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

LOG = logging.getLogger("cnl2")
LOG_LEVEL = getattr(
    logging, os.environ.get("CNL2_LOG_LEVEL", "info").upper(), logging.INFO
)
PORT = int(os.environ.get("CNL2_PORT", "9666"))
CLIPBOARD = os.environ.get("CNL2_CLIPBOARD", "auto")
NOTIFY = os.environ.get("CNL2_NOTIFY", "1") != "0"
# Passwords in debug logs are opt-IN (2026-12-19): the default keeps them
# out of the journal; set CNL2_LOG_PASSWORD=1 to debug a hoster.
LOG_PASSWORD = os.environ.get("CNL2_LOG_PASSWORD", "0") == "1"
IDLE_TIMEOUT = int(os.environ.get("CNL2_IDLE_TIMEOUT", "300"))
# Store path from the unit; the CLI falls back to $PATH.
OPENSSL = os.environ.get("CNL2_OPENSSL") or shutil.which("openssl")
WL_COPY = os.environ.get("CNL2_WL_COPY") or shutil.which("wl-copy")
XCLIP = os.environ.get("CNL2_XCLIP") or shutil.which("xclip")
NOTIFY_SEND = os.environ.get("CNL2_NOTIFY_SEND") or shutil.which("notify-send")
MAX_BODY = 1024 * 1024

JK_RE = re.compile(r"""return\s*\(?\s*['"]([0-9a-fA-F]+)['"]""")
# 64-hex before 32-hex: AES-256 keys must not be matched as half-keys.
# Lookaround boundaries: a 33/65+ hex run must fail LOUDLY (no key), never
# match a truncated 32/64-char prefix of itself and decrypt garbage with
# a wrong key (2026-12-19 review).
HEX_RE = re.compile(
    r"(?<![0-9a-fA-F])(?:[0-9a-fA-F]{64}|[0-9a-fA-F]{32})(?![0-9a-fA-F])"
)
# Link schemes only (http/https/ftp/ftps + magnet): ANY visited page can
# fire a capture, so arbitrary schemes (file:, smb:, custom OS handlers)
# must never reach the clipboard (2026-12-19 review).
URL_RE = re.compile(r"(?:(?:https?|ftps?)://|magnet:)\S+", re.I)
CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]+")


class TooLarge(Exception):
    pass


def state_dir():
    runtime = os.environ.get("RUNTIME_DIRECTORY")
    if runtime:
        return Path(runtime.split(":")[0])
    base = os.environ.get("XDG_RUNTIME_DIR")
    if base:
        return Path(base) / "cnl2"
    return Path(tempfile.gettempdir()) / f"cnl2-{os.getuid()}"


STATE_DIR = state_dir()
LAST_TXT = STATE_DIR / "last.txt"
LAST_JSON = STATE_DIR / "last.json"
STATE_LOCK = threading.Lock()

# Monotonic timestamp of the last served request (idle-watchdog reference).
LAST_REQUEST = time.monotonic()


def parse_jk(jk):
    """Extract the AES key: 32 hex chars (AES-128) or 64 (AES-256)."""
    match = JK_RE.search(jk)
    if match and len(match.group(1)) in (32, 64):
        hex_key = match.group(1)
    else:
        match = HEX_RE.search(jk)
        if not match:
            raise ValueError("no 32/64-hex-digit key found in jk")
        hex_key = match.group(0)
    key = bytes.fromhex(hex_key)
    if len(key) not in (16, 32):
        raise ValueError(f"key must be 16 or 32 bytes, got {len(key)}")
    return key


def _aes_cbc_decrypt(key, iv, data):
    if OPENSSL is None:
        raise ValueError("openssl not found (set CNL2_OPENSSL)")
    try:
        proc = subprocess.run(
            [
                OPENSSL,
                "enc",
                "-d",
                f"-aes-{len(key) * 8}-cbc",
                "-K",
                key.hex(),
                "-iv",
                iv.hex(),
                "-nopad",
            ],
            input=data,
            capture_output=True,
            check=True,
            timeout=10,
        )
    except (subprocess.SubprocessError, OSError) as exc:
        raise ValueError(f"openssl decrypt failed: {exc}") from exc
    return proc.stdout


def _strip_padding(plain):
    # Valid PKCS#7 is stripped; zero-padded payloads fall through to the
    # NUL strip (a false PKCS#7 match would need the zero-pad region to
    # spell [n]*n — negligible).
    if plain:
        n = plain[-1]
        if 1 <= n <= 16 and plain[-n:] == bytes([n]) * n:
            return plain[:-n]
    return plain.rstrip(b"\x00")


def decrypt(jk, crypted):
    key = parse_jk(jk)
    # Spaces are form-encoding artifacts (they stand for "+"); other
    # whitespace is line-wrap noise. urlsafe variants map back, and a
    # stripped "=" pad is restored (recoverable while len % 4 != 1 —
    # beyond that the payload is genuinely corrupt and b64decode fails
    # loudly, as before).
    encoded = crypted.replace(" ", "+")
    encoded = re.sub(r"\s+", "", encoded).replace("-", "+").replace("_", "/")
    encoded += "=" * (-len(encoded) % 4)
    raw = base64.b64decode(encoded, validate=False)
    if not raw or len(raw) % 16:
        raise ValueError("crypted is not a multiple of 16 bytes")

    # CNL2 rule: IV = key (its first 16 bytes — the whole key at 128).
    candidates = [(raw, key[:16])]
    if len(raw) >= 32:
        # Some sites prepend the IV instead of using the key as IV.
        candidates.append((raw[16:], raw[:16]))

    fallback = None
    partial = None
    for data, iv in candidates:
        plain = _strip_padding(_aes_cbc_decrypt(key, iv, data))
        for encoding in ("utf-8", "latin-1"):
            try:
                text = plain.decode(encoding)
            except UnicodeDecodeError:
                continue
            if URL_RE.match(text):
                # Starts with a URL: best candidate, return immediately.
                # (A prepended-IV payload decrypted with IV=key yields junk
                # + the real URLs; the correct candidate starts clean.)
                return text
            if partial is None and URL_RE.search(text):
                # Contains a URL somewhere (same regex as above — magnet:
                # payloads have no ://): salvage with the junk prefix; the
                # URL extraction trims it.
                partial = text

    if partial is not None:
        return partial
    # A wrong key latin-1-decodes to *something* — never accept text
    # without a URL in it as success (Brave review 2026-12-09: the old
    # fallback put garbage on the clipboard with a 200).
    raise ValueError("decrypted payload contains no URL (wrong key?)")


def extract_urls(text):
    # Control chars (incl. NUL padding remnants) become separators, so
    # neighboring URLs can never fuse into one bogus URL.
    text = CTRL_RE.sub("\n", text)

    first = URL_RE.search(text)
    if first:
        text = text[first.start():]

    urls = []
    seen = set()
    for line in text.splitlines():
        for url in URL_RE.findall(line):
            if url not in seen:
                seen.add(url)
                urls.append(url)
    # No line-fallback: non-URL text is junk (wrong key or a hostile
    # urls= payload) — make_result raises "no links found" on [].
    return urls


def make_result(fields):
    urls = fields.get("urls") or ""
    jk = fields.get("jk") or ""
    crypted = fields.get("crypted") or ""
    password = fields.get("passwords") or fields.get("password") or ""
    source = (
        fields.get("source")
        or fields.get("package")
        or fields.get("referer")
        or ""
    )

    if urls:
        # parse_qs already percent-decoded the form value; a second unquote
        # would corrupt URLs containing literal %XX (e.g. %20 → space, then
        # URL_RE truncates there).
        text = urls
    else:
        if not jk or not crypted:
            raise ValueError("missing jk/crypted (or urls)")
        text = decrypt(jk, crypted)

    links = extract_urls(text)
    if not links:
        raise ValueError("no links found in payload")
    return {"urls": links, "password": password, "source": source}


def format_text(result):
    return "\n".join(result["urls"])


def save_result(result):
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    text = format_text(result) + "\n"
    meta = {
        "urls": result["urls"],
        "password": result["password"],
        "source": result["source"],
    }
    with STATE_LOCK:
        for path, content in (
            (LAST_TXT, text),
            (LAST_JSON, json.dumps(meta, ensure_ascii=False)),
        ):
            tmp = path.with_name(path.name + ".tmp")
            tmp.write_text(content, encoding="utf-8")
            os.chmod(tmp, 0o600)
            tmp.replace(path)


def read_last_text():
    try:
        return LAST_TXT.read_text(encoding="utf-8")
    except FileNotFoundError:
        return "No links captured yet.\n"


def read_last_json():
    try:
        return json.loads(LAST_JSON.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError):
        return {"urls": [], "password": "", "source": ""}


def _wayland_display():
    display = os.environ.get("WAYLAND_DISPLAY")
    if display:
        return display
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if not runtime:
        return None
    for path in sorted(Path(runtime).glob("wayland-*")):
        if path.is_socket():
            return path.name
    return None


def copy_clipboard(text):
    mode = CLIPBOARD
    data = text.encode()

    if mode in ("auto", "wayland") and WL_COPY:
        display = _wayland_display()
        if display:
            env = os.environ.copy()
            env["WAYLAND_DISPLAY"] = display
            try:
                subprocess.run(
                    [WL_COPY, "--type", "text/plain"],
                    input=data,
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=True,
                    timeout=10,
                )
                return "wl-copy"
            except (OSError, subprocess.SubprocessError) as exc:
                LOG.warning("wl-copy failed: %s", exc)
                if mode == "wayland":
                    return None

    if mode in ("auto", "x11") and XCLIP:
        env = os.environ.copy()
        env.setdefault("DISPLAY", ":0")
        try:
            subprocess.run(
                [XCLIP, "-selection", "clipboard"],
                input=data,
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
                timeout=10,
            )
            return "xclip"
        except (OSError, subprocess.SubprocessError) as exc:
            LOG.warning("xclip failed: %s", exc)

    return None


def notify(result, copied=True):
    if not NOTIFY or not NOTIFY_SEND:
        return
    count = len(result["urls"])
    verb = "copied to clipboard" if copied else "captured (not copied, see /last)"
    body = f"{count} link{'s' if count != 1 else ''} {verb}"
    if result["password"]:
        body += " (password captured)"
    try:
        subprocess.run(
            [NOTIFY_SEND, "-a", "CNL2", "CNL2", body],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        LOG.debug("notify-send failed: %s", exc)


def record(result):
    """Durable half of a capture: journal lines + /last state (fast)."""
    # Per-URL and password lines are DEBUG: the journal keeps ONE line per
    # capture (in deliver), not a URL history (CNL2_LOG_LEVEL=debug
    # restores everything).
    for url in result["urls"]:
        LOG.debug("%s", url)
    if result["password"]:
        LOG.debug(
            "password: %s",
            result["password"] if LOG_PASSWORD else "<hidden>",
        )

    try:
        save_result(result)
    except OSError as exc:
        LOG.warning("could not save last result: %s", exc)


def deliver(result):
    """Best-effort half: clipboard + desktop notification (slow, failable)."""
    text = format_text(result)
    backend = copy_clipboard(text)
    # %.80r reprs it — an empty source logs as '' instead of quoting a
    # made-up placeholder.
    source = result["source"]
    # %.80r: source is page-controlled — repr + cap keeps hostile
    # newlines from forging journal lines.
    if backend:
        LOG.info(
            "captured %d link(s) from %.80r via %s",
            len(result["urls"]),
            source,
            backend,
        )
    elif CLIPBOARD == "none":
        # Deliberate config, not a failure — don't warn on every capture.
        LOG.info(
            "captured %d link(s) from %.80r (clipboard disabled)",
            len(result["urls"]),
            source,
        )
    else:
        LOG.warning(
            "captured %d link(s) from %.80r, no clipboard backend worked",
            len(result["urls"]),
            source,
        )
    notify(result, copied=bool(backend))


def parse_multipart(body, content_type):
    match = re.search(r'boundary="?([^";]+)"?', content_type)
    if not match:
        return {}
    boundary = b"--" + match.group(1).encode()
    fields = {}
    # Strip exactly the framing CRLF around each part — a blanket
    # strip(b"\r\n-") ate trailing dashes from values ("abc-" → "abc",
    # Brave review 2026-12-09).
    for part in body.split(boundary)[1:]:
        if part.startswith(b"--"):
            break  # closing boundary marker
        part = part.removeprefix(b"\r\n").removesuffix(b"\r\n")
        if not part or b"\r\n\r\n" not in part:
            continue
        head, value = part.split(b"\r\n\r\n", 1)
        name = re.search(rb'name="([^"]+)"', head)
        if name:
            fields[name.group(1).decode("utf-8", "replace")] = (
                value.decode("utf-8", "replace")
            )
    return fields


class Handler(BaseHTTPRequestHandler):
    server_version = "cnl2/1.0"
    protocol_version = "HTTP/1.1"
    # Caps idle keep-alive connections (we speak HTTP/1.1) and bounds how
    # long server_close() waits on in-flight handlers at idle exit.
    timeout = 15

    def log_message(self, fmt, *args):
        # Request lines are DEBUG (switchable to INFO via
        # custom.cnl2.logLevel): during the 2026-12-08 Brave permission
        # hunt they were the decisive evidence, but they also put the full
        # jk/crypted query of GET submissions into the journal and fire on
        # every page visit (jdcheck probe). Failures keep their own
        # WARN line regardless of level. Referer/Origin name the page —
        # that origin is what needs the Brave "Apps on device" permission.
        # self.headers may not exist for malformed request lines (send_error
        # before parsing) — log without the origin then.
        headers = getattr(self, "headers", None) or {}
        where = headers.get("Referer") or headers.get("Origin") or "-"
        LOG.debug("%s %s (%s)", self.address_string(), fmt % args, where)

    def _send(
        self,
        status,
        body,
        content_type="text/plain; charset=utf-8",
        cors=False,
    ):
        # CORS policy (2026-12-08, replaces the blanket no-CORS rule):
        # ACAO is echoed ONLY on /flash/add* responses when the request
        # carried an Origin — those bodies are the JD-exact "success"
        # line / the failure line, nothing sensitive, and the hoster page
        # needs them to show its success state. /last, /last.json, / and
        # /decrypt stay CORS-dark: no website may ever READ captured
        # links/passwords. A passed preflight grants a capture
        # (form-POSTs could always do that), never read access.
        data = body.encode("utf-8")
        self.send_response(status)
        if self.close_connection:
            # Set before _send for unread-body responses (403/413) or when
            # the client asked to close — tell the peer, keep-alive stays
            # honest.
            self.send_header("Connection", "close")
        if cors:
            origin = self.headers.get("Origin")
            if origin:
                self.send_header("Access-Control-Allow-Origin", origin)
                # An origin-conditional header: caches must not reuse an
                # A-origin answer for a B-origin request.
                self.send_header("Vary", "Origin")
        # Explicit types everywhere; nothing gets sniffed into HTML, and
        # per-capture state (/last*, /) is never cached.
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def _host_ok(self):
        host = (self.headers.get("Host") or "").lower()
        allowed = {
            f"127.0.0.1:{PORT}",
            f"localhost:{PORT}",
            f"[::1]:{PORT}",
            "127.0.0.1",
            "localhost",
            "[::1]",
        }
        return host in allowed

    def _read_form(self):
        parsed = urllib.parse.urlsplit(self.path)
        fields = {
            key: values[-1]
            for key, values in urllib.parse.parse_qs(
                parsed.query, keep_blank_values=True
            ).items()
        }

        if self.command == "POST":
            length = int(self.headers.get("Content-Length") or 0)
            if length > MAX_BODY:
                raise TooLarge(length)
            body = self.rfile.read(length) if length > 0 else b""
            ctype = self.headers.get("Content-Type") or ""
            if "multipart/form-data" in ctype.lower():
                fields.update(parse_multipart(body, ctype))
            else:
                text = body.decode("utf-8", "replace")
                for key, values in urllib.parse.parse_qs(
                    text, keep_blank_values=True
                ).items():
                    fields[key] = values[-1]

        return parsed.path, fields

    def _handle(self):
        global LAST_REQUEST
        LAST_REQUEST = time.monotonic()

        if not self._host_ok():
            LOG.warning(
                "403: Host %r not allowed (proxy bypass? port mismatch?)",
                self.headers.get("Host") or "<none>",
            )
            # The request body stays unread: this connection must not be
            # reused for a keep-alive next request.
            self.close_connection = True
            self._send(403, "Forbidden\n")
            return

        try:
            path, fields = self._read_form()
        except TooLarge as exc:
            LOG.warning(
                "413: request body of %s bytes exceeds the %d-byte cap",
                exc.args[0],
                MAX_BODY,
            )
            # Same: the body was never read.
            self.close_connection = True
            self._send(413, "payload too large\n")
            return
        path = path.rstrip("/") or "/"

        if path == "/jdcheck.js":
            self._send(
                200,
                "jdownloader=true;\nvar version='42707';\n",
                "application/javascript; charset=utf-8",
            )
            return

        if path == "/crossdomain.xml":
            self._send(
                200,
                '<?xml version="1.0"?>\n'
                '<cross-domain-policy>\n'
                '  <allow-access-from domain="*" />\n'
                "</cross-domain-policy>\n",
                "text/xml; charset=utf-8",
            )
            return

        if path == "/flash/checkSupportForUrl":
            self._send(200, "true")
            return

        if path == "/last":
            self._send(200, read_last_text())
            return

        if path == "/last.json":
            self._send(
                200,
                json.dumps(read_last_json(), ensure_ascii=False),
                "application/json; charset=utf-8",
            )
            return

        if path == "/decrypt":
            try:
                result = make_result(fields)
            except ValueError as exc:
                LOG.warning("400 /decrypt: %s", exc)
                self._send(400, f"error: {exc}\n")
                return
            self._send(200, format_text(result) + "\n")
            return

        if path in ("/flash/add", "/flash/addcrypted2"):
            try:
                result = make_result(fields)
            except ValueError as exc:
                # The 2026-12-08 live case: a silent 400 made "clicked,
                # nothing happened" undiagnosable — always surface why,
                # with the jk verbatim (a public value the page sent).
                LOG.warning(
                    "400 %s: %s (source=%.80r, jk=%.80r)",
                    path,
                    exc,
                    fields.get("source") or "",
                    fields.get("jk") or "",
                )
                self._send(400, f"failed: {exc}\r\n", cors=True)
                return
            # The durable part (journal + /last — fast local writes)
            # completes BEFORE the response, so /last is current the
            # moment the client sees 200; clipboard/notify (slow,
            # failable) follow the response. Every step is guarded: a
            # vanished client must not drop the capture, and a
            # post-response error must not try to 500 after the 200 went
            # out. Body is the JD-exact "success\r\n" — some hoster
            # scripts check for that literal.
            try:
                record(result)
            except Exception:
                LOG.exception("record failed")
            try:
                self._send(200, "success\r\n", cors=True)
            except OSError:
                LOG.debug("client left before the response; capturing anyway")
            try:
                deliver(result)
            except Exception:
                LOG.exception("capture delivery failed")
            return

        if path == "/flash/addcrypted":
            LOG.warning("CNL1 DLC container received; only CNL2 is supported")
            self._send(501, "failed: CNL1 DLC containers are not supported\r\n")
            return

        if path in ("/flash", "/"):
            if path == "/":
                self._send(200, index_html(), "text/html; charset=utf-8")
            else:
                self._send(200, "JDownloader\r\n")
            return

        self._send(404, "Not found\n")

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        try:
            self._handle()
        except (BrokenPipeError, ConnectionResetError, socket.timeout):
            # Client hang-ups are routine (browser closes the tab/preconnect)
            # — no traceback noise for them. The connection is done either
            # way: leftover body bytes (timeout mid-POST) must not be
            # parsed as a next request line.
            self.close_connection = True
            LOG.debug("client went away mid-request")
        except Exception as exc:
            LOG.exception("request failed")
            try:
                self._send(500, f"error: {exc}\n")
            except Exception:
                pass

    do_POST = do_GET

    def do_OPTIONS(self):
        # CORS preflight. Real hoster helpers POST via fetch/XHR, so the
        # browser preflights — hide.cx's "OPTIONS /flash/add" 501'd here
        # until 2026-12-08 and the page showed "Links could not be
        # transferred" BEFORE ever POSTing (upstream JD/pyLoad reject
        # OPTIONS the same way). Answer the preflight so the POST goes
        # out; read access stays controlled by _send (never on /last*).
        global LAST_REQUEST
        LAST_REQUEST = time.monotonic()

        if not self._host_ok():
            LOG.warning(
                "403 preflight: Host %r not allowed",
                self.headers.get("Host") or "<none>",
            )
            self.close_connection = True
            self._send(403, "Forbidden\n")
            return

        requested = self.headers.get("Access-Control-Request-Headers")
        LOG.debug(
            "preflight from %s: method=%s asks=%s",
            self.headers.get("Origin") or "-",
            self.headers.get("Access-Control-Request-Method") or "-",
            requested or "-",
        )
        self.send_response(204)
        origin = self.headers.get("Origin")
        if origin:
            self.send_header("Access-Control-Allow-Origin", origin)
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        if requested:
            self.send_header("Access-Control-Allow-Headers", requested)
        # Legacy Private-Network draft header — ignored by browsers today,
        # keeps the preflight valid if Chrome revives PNA enforcement.
        self.send_header("Access-Control-Allow-Private-Network", "true")
        self.send_header("Access-Control-Max-Age", "86400")
        self.send_header("Content-Length", "0")
        self.end_headers()


class Server(ThreadingHTTPServer):
    # Non-daemon request threads (block_on_close stays True): server_close()
    # joins in-flight handlers, so an accepted capture can never be killed
    # mid-request by the idle exit (Brave review 2026-12-09).
    daemon_threads = False

    def handle_error(self, request, client_address):
        # socketserver's default dumps a traceback for everything —
        # including the routine RST a browser sends when it drops a
        # keep-alive. Those errors happen in the framework AROUND
        # _handle (e.g. readline for the next request), so do_GET's
        # catch never sees them.
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionError, TimeoutError)):
            LOG.debug("connection error from %s: %s", client_address, exc)
            return
        LOG.exception("unhandled error serving %s", client_address)


def index_html():
    data = read_last_json()
    links = "\n".join(data.get("urls", []))
    password = data.get("password", "")
    source = data.get("source", "")
    return f"""<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>CNL2 decryptor</title>
<style>
  body {{ font: 16px/1.4 system-ui, sans-serif; max-width: 60rem;
         margin: 2rem auto; padding: 0 1rem; }}
  textarea {{ width: 100%; min-height: 12rem;
              font: 14px/1.4 monospace; }}
  input {{ width: 100%; font: 14px/1.4 monospace; }}
  .muted {{ color: #666; }}
</style>
<h1>CNL2 decryptor</h1>
<p class="muted">Listening on <code>127.0.0.1:{PORT}</code>; last source
<code>{html.escape(source or "-")}</code>.</p>
<h2>Links</h2>
<textarea readonly>{html.escape(links)}</textarea>
<h2>Password</h2>
<input readonly value="{html.escape(password)}">
<p class="muted">Links are copied to the clipboard; the latest capture
lives on this page and <code>/last</code>.</p>
</html>
"""


class _FormParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.fields = {}
        self._textarea = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        name = attrs.get("name")
        if tag == "input" and name:
            self.fields[name] = attrs.get("value", "")
        elif tag == "textarea" and name:
            self._textarea = name
            self.fields.setdefault(name, "")

    def handle_endtag(self, tag):
        if tag == "textarea":
            self._textarea = None

    def handle_data(self, data):
        if self._textarea:
            self.fields[self._textarea] += data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jk", help="jk value (JS function returning hex)")
    parser.add_argument("--crypted", help="base64 crypted value")
    parser.add_argument("--urls", help="plain urls value (plain CNL2)")
    parser.add_argument("--password", default="", help="passwords value")
    parser.add_argument("--source", default="", help="source/package name")
    parser.add_argument(
        "--html",
        action="store_true",
        help="read a CNL2 HTML form from stdin",
    )
    parser.add_argument(
        "--clipboard",
        action="store_true",
        help="copy the links to the clipboard",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="print JSON instead of plain text",
    )
    args = parser.parse_args()

    fields = {}
    if args.html:
        form = _FormParser()
        form.feed(sys.stdin.read())
        fields.update(form.fields)
    if args.jk:
        fields["jk"] = args.jk
    if args.crypted:
        fields["crypted"] = args.crypted
    if args.urls:
        fields["urls"] = args.urls
    if args.password:
        fields["passwords"] = args.password
    if args.source:
        fields["source"] = args.source

    run_cli = bool(args.html or args.jk or args.crypted or args.urls)
    if run_cli:
        if not fields:
            parser.error("no CNL2 fields found")
        try:
            result = make_result(fields)
        except ValueError as exc:
            parser.error(str(exc))

        if args.json:
            print(json.dumps(result, ensure_ascii=False))
        else:
            print(format_text(result))
            if result["password"]:
                print(f"password: {result['password']}", file=sys.stderr)

        if args.clipboard:
            backend = copy_clipboard(format_text(result))
            if backend:
                print(f"copied to clipboard via {backend}", file=sys.stderr)
            else:
                print("no clipboard backend available", file=sys.stderr)
        return

    serve()


def _systemd_sockets():
    """Pre-bound listeners when started by cnl2.socket (socket activation)."""
    try:
        n = int(os.environ.get("LISTEN_FDS", "0"))
    except ValueError:
        return []
    pid = os.environ.get("LISTEN_PID")
    if not pid or int(pid) != os.getpid():
        return []
    socks = []
    for i in range(n):
        try:
            socks.append(socket.socket(fileno=3 + i))
        except OSError as exc:
            LOG.warning("ignoring inherited fd %d: %s", 3 + i, exc)
    return socks


def _wrap_inherited(sock):
    # Adopt a systemd-passed listening socket: TCPServer would create its
    # own socket in __init__; close that one and swap in the inherited fd.
    server = Server(("127.0.0.1", PORT), Handler, bind_and_activate=False)
    server.socket.close()
    server.socket = sock
    return server


def _start_idle_watchdog(servers):
    if IDLE_TIMEOUT <= 0:
        return

    def watch():
        while True:
            time.sleep(min(30, max(1, IDLE_TIMEOUT // 4)))
            if time.monotonic() - LAST_REQUEST < IDLE_TIMEOUT:
                continue
            LOG.debug(
                "idle for %ds, exiting (cnl2.socket re-spawns on demand)",
                IDLE_TIMEOUT,
            )
            for server in servers:
                server.shutdown()
            return

    watchdog = threading.Thread(target=watch, daemon=True)
    watchdog.start()


class JournalFormatter(logging.Formatter):
    """Prefixes records with journald's <N> priority.

    systemd sets SyslogLevelPrefix (default on) for unit stdout streams,
    so `journalctl --user -t cnl2-decrypt -p warning` filters correctly;
    direct CLI runs never use this formatter.
    """

    PRI = {logging.DEBUG: 7, logging.INFO: 6, logging.WARNING: 4, logging.ERROR: 3}

    def format(self, record):
        return f"<{self.PRI.get(record.levelno, 6)}>{super().format(record)}"


def serve():
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Under systemd (INVOCATION_ID set) every line carries a <N> priority;
    # manual runs (and the test battery, which greps plain lines) stay
    # prefix-free.
    handler = logging.StreamHandler(sys.stdout)
    if os.environ.get("INVOCATION_ID"):
        handler.setFormatter(JournalFormatter("%(message)s"))
    else:
        handler.setFormatter(logging.Formatter("%(message)s"))
    root = logging.getLogger()
    root.addHandler(handler)
    root.setLevel(LOG_LEVEL)

    inherited = _systemd_sockets()
    if inherited:
        servers = [_wrap_inherited(sock) for sock in inherited]
        LOG.debug(
            "CNL2 decryptor on %d inherited socket(s), port %d; "
            "idle exit after %ds",
            len(servers),
            PORT,
            IDLE_TIMEOUT,
        )
    else:
        servers = []
        try:
            servers.append(Server(("127.0.0.1", PORT), Handler))
        except OSError as exc:
            if os.environ.get("INVOCATION_ID"):
                # Spawned by systemd OUTSIDE socket activation (e.g. an
                # out-of-band restart of the inactive unit during an HM
                # switch): the port holder is then our own cnl2.socket.
                # Exit 0 = "idle", no failure noise; the socket re-triggers
                # the service on the next click. systemd already journals
                # the start/stop, so this line is debug-only.
                LOG.debug("port %d already held (by cnl2.socket); exiting", PORT)
                return
            LOG.error("cannot bind 127.0.0.1:%d: %s", PORT, exc)
            LOG.error(
                "is JDownloader/pyLoad (or an already-running cnl2 service) "
                "listening on this port?"
            )
            sys.exit(1)
        LOG.debug("CNL2 decryptor listening on http://127.0.0.1:%d", PORT)

        class Server6(Server):
            address_family = socket.AF_INET6

        try:
            server6 = Server6(("::1", PORT), Handler)
        except OSError:
            pass
        else:
            servers.append(server6)
            LOG.debug("CNL2 decryptor also listening on http://[::1]:%d", PORT)

    for extra in servers[1:]:
        threading.Thread(target=extra.serve_forever, daemon=True).start()

    _start_idle_watchdog(servers)

    try:
        servers[0].serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        for extra in servers[1:]:
            extra.shutdown()
            extra.server_close()
        servers[0].server_close()


if __name__ == "__main__":
    main()
