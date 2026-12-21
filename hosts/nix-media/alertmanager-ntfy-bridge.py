from concurrent.futures import ThreadPoolExecutor
from email.header import Header
from http import HTTPStatus
import http.server
import json
import logging
import os
from pathlib import Path
import signal
import sys
import threading
import urllib.request

logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
log = logging.getLogger("alertmanager-ntfy-bridge")

MAX_BODY_BYTES = 1_048_576
PRIORITY_MAP = {"critical": "urgent", "warning": "high"}
TAG_MAP = {"critical": "fire,critical", "warning": "rotating_light,warning"}

try:
    cred_dir = os.environ.get("CREDENTIALS_DIRECTORY", "")
    NTFY_URL = (Path(cred_dir) / "ntfy_url").read_text(encoding="utf-8").strip()
except Exception as e:
    log.error("Failed to load ntfy_url secret: %s", e)
    sys.exit(1)


def send_alert(alert):
    try:
        labels = alert.get("labels", {})
        annotations = alert.get("annotations", {})
        severity = labels.get("severity", "warning")
        # Flatten newlines: the alertname lands in the Title header.
        name = " ".join(str(labels.get("alertname", "Alert")).splitlines())
        message = annotations.get("summary") or annotations.get("description") or "No details"

        if alert.get("status") == "resolved":
            title, tags = f"Resolved: {name}", "white_check_mark,resolved"
        else:
            title, tags = f"Alert: {name}", TAG_MAP.get(severity, "information_source")

        req = urllib.request.Request(NTFY_URL, data=str(message).encode("utf-8"))
        # RFC 2047-encode the title: ntfy also accepts raw UTF-8 headers,
        # but Python's http.client encodes header values as latin-1, so
        # raw UTF-8 would arrive corrupted — encoded-words round-trip.
        req.add_header("Title", Header(title, "utf-8").encode(maxlinelen=0))
        req.add_header("Priority", PRIORITY_MAP.get(severity, "default"))
        req.add_header("Tags", tags)

        with urllib.request.urlopen(req, timeout=10):
            return True
    except Exception as e:
        log.error("Failed to send alert to ntfy: %s", e)
        return False


class AlertHandler(http.server.BaseHTTPRequestHandler):
    timeout = 30

    def reply(self, status):
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        self.reply(HTTPStatus.OK if self.path == "/health" else HTTPStatus.NOT_FOUND)

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            if length < 0:
                raise ValueError("negative Content-Length")
            if length > MAX_BODY_BYTES:
                self.reply(HTTPStatus.REQUEST_ENTITY_TOO_LARGE)
                return
            body = json.loads(self.rfile.read(length))
            alerts = body["alerts"]
            if not isinstance(alerts, list) or not all(isinstance(a, dict) for a in alerts):
                raise ValueError("invalid alerts")
        except (ValueError, KeyError, TypeError):
            self.reply(HTTPStatus.BAD_REQUEST)
            return

        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(send_alert, alerts))

        # 502 makes Alertmanager retry the whole group (with backoff, so more
        # than once per group_interval), and alerts that DID reach ntfy get
        # re-pushed — accepted duplicates in exchange for not silently
        # dropping the failed ones.
        self.reply(HTTPStatus.OK if all(results) else HTTPStatus.BAD_GATEWAY)

    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    # Port from the unit (BRIDGE_PORT in monitoring.nix — single source with the
    # Alertmanager webhook target).
    port = int(os.environ.get("BRIDGE_PORT", "9095"))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), AlertHandler)
    # In-flight sends must finish before exit, so shutdown is not lossy.
    server.daemon_threads = False
    signal.signal(
        signal.SIGTERM,
        lambda *_: threading.Thread(target=server.shutdown).start(),
    )
    log.info("Listening on 127.0.0.1:%d", port)
    server.serve_forever()
    server.server_close()
