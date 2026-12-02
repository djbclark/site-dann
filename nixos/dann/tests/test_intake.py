"""Tests for `nixos/dann/intake.py` — the site's write-only message intake.

The tests run the REAL file (the same bytes the Nix module installs) on an ephemeral loopback port and
drive it with ordinary HTTP requests. No host, no tailnet, no daemon.

They are about the caps and the refusals, because those are the parts that matter if this is ever reached
by something other than a polite reader: an uncapped body, an unbounded inbox and an echo of what was sent
are the three ways a small form becomes a problem.

Run from the repository root:

    python3 -m unittest discover -s nixos/dann/tests -p 'test_intake.py' -v
"""

import importlib.util
import json
import os
import pathlib
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

TOOL = pathlib.Path(__file__).resolve().parents[1] / "intake.py"


def load():
    spec = importlib.util.spec_from_file_location("dann_intake_under_test", TOOL)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class IntakeTests(unittest.TestCase):
    def setUp(self):
        self.mod = load()
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name) / "inbox"
        self.intake = self.mod.Intake(self.dir)
        self.server = self.mod.make_server("127.0.0.1", 0, self.intake)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/reach/intake"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()

    # ── looking around ───────────────────────────────────────────────────────────────────────────────
    def post(self, message=None, *, fields=None, ctype="application/x-www-form-urlencoded",
             headers=None, method="POST"):
        """Form-encode `fields`, or a bare `message`; `ctype="text/plain"` posts the string as a body."""
        if ctype == "application/x-www-form-urlencoded":
            body = urllib.parse.urlencode(fields if fields is not None else {"message": message or ""})
        else:
            body = message or ""
        data = body.encode()
        request = urllib.request.Request(self.url, data=data if method == "POST" else None,
                                         method=method,
                                         headers={"Content-Type": ctype, **(headers or {})})
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, response.read().decode()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read().decode()

    def files(self):
        return sorted(self.dir.iterdir()) if self.dir.exists() else []

    # ── the happy path ───────────────────────────────────────────────────────────────────────────────
    def test_a_message_becomes_one_file_with_its_metadata(self):
        status, text = self.post(fields={"from": "a sibling", "message": "hello Dann"},
                                 headers={"Tailscale-User-Login": "eve@example.ts.net"})
        self.assertEqual(status, 202, text)
        self.assertIn("received", text)
        files = self.files()
        self.assertEqual(len(files), 1)
        content = files[0].read_text()
        self.assertIn("from: a sibling", content)
        self.assertIn("tailnet_login: eve@example.ts.net", content)
        self.assertIn("hello Dann", content)
        self.assertEqual(files[0].stat().st_mode & 0o777, 0o640)

    def test_plain_text_body_is_accepted(self):
        status, _ = self.post("just a line of text", ctype="text/plain")
        self.assertEqual(status, 202)
        self.assertIn("just a line of text", self.files()[0].read_text())

    def test_missing_login_header_is_recorded_as_unknown_not_guessed(self):
        self.post("hi")
        self.assertIn("tailnet_login: unknown", self.files()[0].read_text())

    # ── the refusals ────────────────────────────────────────────────────────────────────────────────
    def test_empty_message_is_refused(self):
        status, text = self.post(fields={"message": "   "})
        self.assertEqual(status, 400, text)
        self.assertEqual(self.files(), [])

    def test_oversized_body_is_refused_before_it_is_read(self):
        status, text = self.post("x" * (self.mod.MAX_BYTES + 1))
        self.assertEqual(status, 413, text)
        self.assertEqual(self.files(), [])

    def test_a_long_message_is_capped_not_dropped(self):
        status, _ = self.post("y" * (self.mod.MAX_MESSAGE + 50))
        self.assertEqual(status, 202)
        content = self.files()[0].read_text()
        self.assertLessEqual(len(content), self.mod.MAX_MESSAGE + 200)  # header lines plus the cap

    def test_get_is_not_a_message(self):
        status, text = self.post("", method="GET")
        self.assertEqual(status, 200)
        self.assertIn("POST a message", text)
        self.assertEqual(self.files(), [])

    def test_inbox_ceiling_pauses_rather_than_dropping(self):
        self.intake.max_files_override = 2
        original = self.mod.MAX_FILES
        try:
            self.mod.MAX_FILES = 2
            self.assertEqual(self.post("one")[0], 202)
            self.assertEqual(self.post("two")[0], 202)
            status, text = self.post("three")
            self.assertEqual(status, 503, text)
            self.assertIn("inbox is full", text)
            self.assertEqual(len(self.files()), 2, "nothing is dropped when the ceiling is hit")
        finally:
            self.mod.MAX_FILES = original

    def test_rate_limit_per_identity(self):
        original = self.mod.RATE_LIMIT
        try:
            self.mod.RATE_LIMIT = 2
            headers = {"Tailscale-User-Login": "noisy@example.ts.net"}
            self.assertEqual(self.post("one", headers=headers)[0], 202)
            self.assertEqual(self.post("two", headers=headers)[0], 202)
            status, text = self.post("three", headers=headers)
            self.assertEqual(status, 429, text)
            # …and a different sender is unaffected.
            self.assertEqual(self.post("other", headers={"Tailscale-User-Login": "quiet@x"})[0], 202)
        finally:
            self.mod.RATE_LIMIT = original

    def test_the_response_never_echoes_what_was_sent(self):
        marker = "<script>alert(1)</script>"
        status, text = self.post(fields={"from": marker, "message": marker})
        self.assertEqual(status, 202)
        self.assertNotIn("script", text)
        self.assertIn("script", self.files()[0].read_text(), "it is stored, just never reflected")

    def test_control_characters_are_stripped_from_the_sender_line(self):
        status, _ = self.post(fields={"from": "a\nb\x00c", "message": "hi"})
        self.assertEqual(status, 202)
        self.assertIn("from: a b c", self.files()[0].read_text())

    # ── the module's own pieces ─────────────────────────────────────────────────────────────────────
    def test_filenames_sort_by_time_and_never_collide(self):
        now = datetime(2026, 12, 2, 3, 4, 5, tzinfo=timezone.utc)
        names = {self.mod.filename(now) for _ in range(200)}
        self.assertEqual(len(names), 200)
        for name in names:
            self.assertTrue(name.startswith("20261202T030405Z-"))
            self.assertTrue(name.endswith(".md"))

    def test_throttle_bookkeeping_expires(self):
        clock = {"now": 1000.0}
        intake = self.mod.Intake(self.dir, clock=lambda: clock["now"])
        for _ in range(self.mod.RATE_LIMIT):
            self.assertFalse(intake.throttled("someone"))
            intake.recent["someone"].append(clock["now"])
        self.assertTrue(intake.throttled("someone"))
        clock["now"] += self.mod.RATE_WINDOW + 1
        self.assertFalse(intake.throttled("someone"), "a full window must forget old posts")

    def test_a_write_failure_is_reported_and_does_not_lie(self):
        intake = self.mod.Intake(Path("/proc/definitely-not-writable/inbox"))
        with self.assertRaises(OSError):
            intake.accept("someone", "hi", "unknown", datetime.now(timezone.utc))


if __name__ == "__main__":
    unittest.main()
