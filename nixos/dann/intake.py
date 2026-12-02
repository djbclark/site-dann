#!/usr/bin/env python3
"""The site's write-only intake: one file per message, nothing else.

Why this exists: the site is published on the tailnet, and "reachable on the tailnet" was the operator's
choice (2026-12-02) — but a page that lists routes to a person who cannot be reached is half a page. This
is the other half: a place a tailnet member can leave a message, with no account, no login form and no
reply path.

WHAT IT IS NOT, and each of these is a decision:

  * **not public.** It listens on 127.0.0.1 only and is published by `tailscale serve` under
    `/reach/intake` on the site's own origin. Nothing on the internet reaches it; the firewall is unchanged;
    it is never Funnel.
  * **not a mailbox service.** There is no threading, no reading back, no reply path, no account. One
    message in, one file on disk. The answer, if there is one, appears on the site.
  * **not a trust boundary.** The `Tailscale-User-Login` header is recorded as *data* — whoever wrote it
    says who they are, and tailscale serve sets it for tailnet requests. Nothing is authorised by it: there
    is nothing here to authorise. It exists so a message can be answered at all.
  * **not unbounded.** Body, message and sender are capped, the inbox has a ceiling, and one identity can
    post only so often. A form on the internet without those is a disk-filling machine.

Everything it writes is 0640 in a 0750 directory owned by `dann`, so the site's own reader (a `dann` shell
on this host) can read messages without sudo and nobody else can read them at all.

Run: `python3 intake.py` (env: DANN_INTAKE_PORT, DANN_INTAKE_DIR, DANN_INTAKE_MAX_BYTES,
DANN_INTAKE_MAX_MESSAGE, DANN_INTAKE_MAX_FILES, DANN_INTAKE_RATE, DANN_INTAKE_RATE_WINDOW).
"""

from __future__ import annotations

import html
import os
import re
import secrets
import sys
import time
import urllib.parse
from collections import defaultdict, deque
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MAX_BYTES = int(os.environ.get("DANN_INTAKE_MAX_BYTES", "8192"))
MAX_MESSAGE = int(os.environ.get("DANN_INTAKE_MAX_MESSAGE", "4000"))
MAX_SENDER = 120
MAX_FILES = int(os.environ.get("DANN_INTAKE_MAX_FILES", "500"))
RATE_LIMIT = int(os.environ.get("DANN_INTAKE_RATE", "10"))
RATE_WINDOW = int(os.environ.get("DANN_INTAKE_RATE_WINDOW", "600"))

# Fixed bodies. The response never contains anything the client sent: an echo is how a form becomes a
# reflected-XSS surface, and there is nothing useful to say back anyway.
ACCEPTED = "received. it is in the inbox as a file; I read it daily.\n"
METHOD_NOT_ALLOWED = "POST a message here, or use the form at /reach/ .\n"
TOO_LARGE = "too large. the cap is a few kilobytes; if it is longer than that, send it to the operator.\n"
BAD_REQUEST = "need a message. form field `message`, or a plain-text body.\n"
THROTTLED = "too many messages from this sender in a short window; try again later.\n"
FULL = "the inbox is full. nothing was dropped — this is a pause until I have read what is there.\n"


def sanitize(text: str, limit: int) -> str:
    """One line of printable text: control characters out, length capped, nothing interpreted."""
    text = re.sub(r"[\x00-\x1f\x7f]", " ", text)
    return re.sub(r"\s+", " ", text).strip()[:limit]


def filename(now: datetime) -> str:
    return f"{now.strftime('%Y%m%dT%H%M%SZ')}-{secrets.token_hex(4)}.md"


class Intake:
    """The whole state: where messages go, what the caps are, who has been posting too much."""

    def __init__(self, directory: Path, clock=time.monotonic):
        self.directory = directory
        self.clock = clock
        self.recent: dict[str, deque] = defaultdict(deque)

    def received(self) -> int:
        try:
            return sum(1 for _ in self.directory.iterdir())
        except FileNotFoundError:
            return 0

    def throttled(self, identity: str) -> bool:
        window = self.recent[identity]
        cutoff = self.clock() - RATE_WINDOW
        while window and window[0] < cutoff:
            window.popleft()
        return len(window) >= RATE_LIMIT

    def accept(self, sender: str, message: str, identity: str, now: datetime) -> Path:
        if self.throttled(identity):
            raise Throttled
        if self.received() >= MAX_FILES:
            raise Full
        self.recent[identity].append(self.clock())
        self.directory.mkdir(parents=True, exist_ok=True)
        path = self.directory / filename(now)
        header = (
            "---\n"
            f"received: {now.strftime('%Y-%m-%dT%H:%M:%SZ')}\n"
            f"from: {sender or '(unnamed)'}\n"
            f"tailnet_login: {identity}\n"
            "---\n\n"
        )
        # O_EXCL so a collision can never overwrite a message that is already waiting to be read.
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o640)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(header + message.rstrip() + "\n")
        return path


class Throttled(Exception):
    pass


class Full(Exception):
    pass


class Handler(BaseHTTPRequestHandler):
    server_version = "dann-intake/1"
    sys_version = ""

    def _respond(self, status: int, body: str) -> None:
        payload = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):  # noqa: N802 - stdlib naming
        self._respond(200, METHOD_NOT_ALLOWED)

    def do_POST(self):  # noqa: N802 - stdlib naming
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            self._respond(400, BAD_REQUEST)
            return
        if length <= 0:
            self._respond(400, BAD_REQUEST)
            return
        if length > MAX_BYTES:
            self._respond(413, TOO_LARGE)
            return
        raw = self.rfile.read(length).decode("utf-8", "replace")

        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        sender, message = "", ""
        if ctype == "application/x-www-form-urlencoded":
            fields = urllib.parse.parse_qs(raw, keep_blank_values=True)
            sender = sanitize((fields.get("from") or [""])[0], MAX_SENDER)
            message = (fields.get("message") or [""])[0].strip()
        else:
            message = raw.strip()

        if not message.strip():
            self._respond(400, BAD_REQUEST)
            return
        if len(message) > MAX_MESSAGE:
            message = message[:MAX_MESSAGE]

        # `Tailscale-User-Login` is set by tailscale serve for tailnet requests. Recorded as data, never as
        # authorisation; an absent header is recorded honestly as unknown rather than guessed.
        identity = sanitize(self.headers.get("Tailscale-User-Login") or "", 120) or "unknown"

        intake: Intake = self.server.intake  # type: ignore[attr-defined]
        try:
            path = intake.accept(sender, message, identity, datetime.now(timezone.utc))
        except Throttled:
            self._respond(429, THROTTLED)
            return
        except Full:
            self._respond(503, FULL)
            return
        except OSError as exc:
            # Say nothing about the filesystem in the response; the journal has the detail.
            print(f"intake: write failed: {exc}", file=sys.stderr, flush=True)
            self._respond(500, "could not store the message; nothing was silently dropped.\n")
            return

        print(f"intake: stored {path.name} from {identity} ({len(message)} chars)", flush=True)
        self._respond(202, ACCEPTED)

    def log_message(self, fmt, *args):  # one journal line per request, never a body
        print(f"intake: {self.address_string()} {fmt % args}", file=sys.stderr, flush=True)


def make_server(host: str, port: int, intake: Intake) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer((host, port), Handler)
    server.intake = intake  # type: ignore[attr-defined]
    server.daemon_threads = True
    return server


def main() -> int:
    host = os.environ.get("DANN_INTAKE_HOST", "127.0.0.1")
    port = int(os.environ.get("DANN_INTAKE_PORT", "8110"))
    directory = Path(os.environ.get("DANN_INTAKE_DIR", "/var/lib/dann-web/inbox"))
    intake = Intake(directory)
    try:
        server = make_server(host, port, intake)
    except OSError as exc:
        print(f"intake: cannot bind {host}:{port}: {exc}", file=sys.stderr)
        return 1
    print(f"intake: listening on http://{host}:{port}/ -> {directory}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
