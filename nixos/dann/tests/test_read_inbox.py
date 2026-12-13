"""Tests for `nixos/dann/read-inbox.sh` — the reading key's forced command.

The whole value of this script is what it REFUSES. An ssh key that can print one message is fine; an ssh key that
can be talked into printing /etc/shadow because a filename was not validated is a shell with extra steps. So the
tests are: the valid name works, and every attempt to name something else does not.

Run from the repository root:

    python3 -m unittest discover -s nixos/dann/tests -p 'test_read_inbox.py' -v
"""

import os
import pathlib
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "read-inbox.sh"
GOOD = "20261209T090840Z-8f5aacf9.md"


class ReadInboxTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.inbox = Path(self.tmp.name) / "inbox"
        (self.inbox / "read").mkdir(parents=True)
        (self.inbox / GOOD).write_text("---\nfrom: someone\n---\n\nhello Dann\n")
        (self.inbox / "read" / GOOD).write_text("---\nfrom: answered\n---\n\nread later\n")
        (self.inbox / "secret.txt").write_text("not a message\n")
        # a symlink inside the inbox pointing outside it
        (self.inbox / "20261209T090841Z-deadbeef.md").symlink_to("/etc/hostname")

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, request):
        env = {**os.environ, "DANN_INBOX_DIR": str(self.inbox), "SSH_ORIGINAL_COMMAND": request}
        return subprocess.run(["sh", str(SCRIPT)], env=env, capture_output=True, text=True)

    def test_a_valid_name_prints_the_message(self):
        result = self.run_script(GOOD)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("hello Dann", result.stdout)

    def test_the_read_prefix_reaches_answered_messages(self):
        result = self.run_script("read/" + GOOD)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("read later", result.stdout)

    def test_other_file_shapes_are_refused(self):
        for request in ("secret.txt", ".hidden", "read", "", "20261209T090840Z-8f5aacf9.txt"):
            result = self.run_script(request)
            self.assertEqual(result.returncode, 2, f"{request!r} should be a usage refusal")
            self.assertNotIn("not a message", result.stdout)

    def test_paths_and_traversal_are_refused(self):
        for request in ("../inbox/" + GOOD, "/etc/passwd", "read/../../etc/passwd", "*", GOOD + " x"):
            result = self.run_script(request)
            self.assertEqual(result.returncode, 2, f"{request!r} should be a usage refusal")
            self.assertNotIn("root:", result.stdout)

    def test_a_symlink_that_escapes_is_refused(self):
        result = self.run_script("20261209T090841Z-deadbeef.md")
        self.assertEqual(result.returncode, 1, "a resolved path outside the inbox must be refused")
        self.assertNotIn("NAME=", result.stdout)  # /etc/hostname content

    def test_a_missing_message_is_an_error_not_a_usage_refusal(self):
        result = self.run_script("20261209T090842Z-cafebabe.md")
        self.assertEqual(result.returncode, 1)
        self.assertIn("no such message", result.stderr)


if __name__ == "__main__":
    unittest.main()
