"""Off-host tests for the two host watchers, `eve-wake.py` and `dann-wake.py`.

Both scripts are meant to be exercised off the host, so these run the REAL files (`nixos/dann/*.py`, the
same bytes the Nix modules install) against a scratch repository with a bare `origin`, a fake `paseo` on
PATH and a fake `git` wrapper that can inject fetch failures. Nothing here touches a network, a daemon
or the host.

Run from the repository root:

    python3 -m unittest discover -s nixos/dann/tests -v
"""
import fcntl
import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

DANN = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DANN_WAKE = os.path.join(DANN, "dann-wake.py")
EVE_WAKE = os.path.join(DANN, "eve-wake.py")
REAL_GIT = shutil.which("git")
BOX = "agents/comm/mailboxes/dann/new"

FAKE_PASEO = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ["FAKE_PASEO_DIR"]
args = sys.argv[1:]
rec = {"argv": args}
if args and args[0] == "send" and "--prompt-file" in args:
    path = args[args.index("--prompt-file") + 1]
    rec["prompt_path"] = path
    with open(path) as fh:
        rec["prompt"] = fh.read()
with open(os.path.join(d, "calls.jsonl"), "a") as fh:
    fh.write(json.dumps(rec) + "\n")
if args and args[0] == "ls":
    with open(os.path.join(d, "ls.json")) as fh:
        sys.stdout.write(fh.read())
    sys.exit(0)
if args and args[0] == "send":
    rc = 0
    if os.path.exists(os.path.join(d, "send_rc")):
        with open(os.path.join(d, "send_rc")) as fh:
            rc = int(fh.read())
    if rc:
        sys.stderr.write("SECRET-DETAIL-THAT-MUST-NOT-LAND-IN-last.run\n")
    sys.exit(rc)
sys.exit(2)
'''

FAKE_GIT = r'''#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
if "fetch" in args:
    d = os.environ["FAKE_GIT_DIR"]
    cf = os.path.join(d, "count")
    n = 0
    if os.path.exists(cf):
        with open(cf) as fh:
            n = int(fh.read())
    with open(cf, "w") as fh:
        fh.write(str(n + 1))
    mode = "ok"
    if os.path.exists(os.path.join(d, "mode")):
        with open(os.path.join(d, "mode")) as fh:
            mode = fh.read().strip()
    if mode.startswith("lockref:") and n < int(mode.split(":")[1]):
        sys.stderr.write("error: cannot lock ref 'refs/remotes/origin/main': is at abc but expected def\n")
        sys.exit(1)
    if mode == "other":
        sys.stderr.write("fatal: unable to access 'https://example.invalid/': Could not resolve host\n")
        sys.exit(128)
os.execv(os.environ["REAL_GIT"], [os.environ["REAL_GIT"]] + args)
'''


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run(argv, cwd=None, env=None):
    done = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True)
    if done.returncode != 0:
        raise AssertionError(f"{argv} rc={done.returncode}\n{done.stdout}\n{done.stderr}")
    return done.stdout


class Scratch(unittest.TestCase):
    """A scratch origin + host checkout + pusher clone, fake paseo and fake git on PATH."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="wake-test-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        t = self.tmp
        self.origin = os.path.join(t, "origin.git")
        self.pusher = os.path.join(t, "pusher")
        self.repo = os.path.join(t, "host-checkout")
        self.state = os.path.join(t, "state")
        self.paseo_dir = os.path.join(t, "paseo")
        self.git_dir = os.path.join(t, "fakegit")
        self.bin = os.path.join(t, "bin")
        self.lock = os.path.join(t, "locks", "fetch.lock")
        for d in (self.paseo_dir, self.git_dir, self.bin):
            os.makedirs(d)
        for name, body in (("paseo", FAKE_PASEO), ("git", FAKE_GIT)):
            p = os.path.join(self.bin, name)
            with open(p, "w") as fh:
                fh.write(body)
            os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR)
        self.env = dict(os.environ)
        self.env.update({
            "PATH": self.bin + os.pathsep + os.environ["PATH"],
            "REAL_GIT": REAL_GIT,
            "FAKE_PASEO_DIR": self.paseo_dir,
            "FAKE_GIT_DIR": self.git_dir,
            "DANN_WAKE_REPO": self.repo,
            "DANN_WAKE_STATE": self.state,
            "EVE_WAKE_REPO": self.repo,
            "EVE_WAKE_STATE": os.path.join(t, "eve-state"),
            "TE_FETCH_LOCK": self.lock,
            "TE_FETCH_BACKOFF": "0,0",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull,
        })
        run([REAL_GIT, "init", "-q", "--bare", "-b", "main", self.origin], env=self.env)
        run([REAL_GIT, "clone", "-q", self.origin, self.pusher], env=self.env)
        with open(os.path.join(self.pusher, "README"), "w") as fh:
            fh.write("x\n")
        self.commit_push("init", add=["README"])
        run([REAL_GIT, "clone", "-q", self.origin, self.repo], env=self.env)
        self.set_ls([self.agent("seat-1", "idle")])

    # --- repository ---
    def commit_push(self, msg, add=(), remove=()):
        g = [REAL_GIT, "-C", self.pusher]
        for p in add:
            run(g + ["add", p], env=self.env)
        for p in remove:
            run(g + ["rm", "-q", p], env=self.env)
        run(g + ["commit", "-q", "-m", msg], env=self.env)
        run(g + ["push", "-q", "origin", "main"], env=self.env)

    def push_mail(self, *ids):
        os.makedirs(os.path.join(self.pusher, BOX), exist_ok=True)
        rels = []
        for i in ids:
            rel = f"{BOX}/{i}.md"
            with open(os.path.join(self.pusher, rel), "w") as fh:
                fh.write(f"from: eve\nsubject: hello {i}\n\nbody\n")
            rels.append(rel)
        self.commit_push("mail " + ",".join(ids), add=rels)

    def drop_mail(self, *ids):
        self.commit_push("claim", remove=[f"{BOX}/{i}.md" for i in ids])

    # --- fakes ---
    @staticmethod
    def agent(id_, status, role="host-correspondent", **extra):
        a = {"id": id_, "shortId": id_[:4], "name": id_, "provider": "x", "status": status,
             "cwd": "/", "labels": ({"ade.role": role} if role else {}), "workspaceId": "w"}
        a.update(extra)
        return a

    def set_ls(self, agents):
        with open(os.path.join(self.paseo_dir, "ls.json"), "w") as fh:
            json.dump(agents, fh)

    def set_send_rc(self, rc):
        with open(os.path.join(self.paseo_dir, "send_rc"), "w") as fh:
            fh.write(str(rc))

    def set_git_mode(self, mode):
        with open(os.path.join(self.git_dir, "mode"), "w") as fh:
            fh.write(mode)

    def fetch_count(self):
        p = os.path.join(self.git_dir, "count")
        if not os.path.exists(p):
            return 0
        with open(p) as fh:
            return int(fh.read())

    def calls(self):
        p = os.path.join(self.paseo_dir, "calls.jsonl")
        if not os.path.exists(p):
            return []
        with open(p) as fh:
            return [json.loads(line) for line in fh if line.strip()]

    def sends(self):
        return [c for c in self.calls() if c["argv"][:1] == ["send"]]

    # --- running ---
    def wake(self):
        done = subprocess.run([sys.executable, DANN_WAKE], env=self.env, capture_output=True, text=True)
        return done.returncode

    def last(self):
        out = {}
        with open(os.path.join(self.state, "last.run")) as fh:
            for line in fh:
                k, _, v = line.rstrip("\n").partition("=")
                out[k] = v
        return out

    def fired(self):
        p = os.path.join(self.state, "fired")
        if not os.path.exists(p):
            return set()
        with open(p) as fh:
            return set(fh.read().split())


class DannWakeScenarios(Scratch):
    def test_idle_labelled_seat_gets_one_send_and_ids_are_fired(self):
        self.push_mail("m1")
        self.assertEqual(self.wake(), 0)
        sends = self.sends()
        self.assertEqual(len(sends), 1)
        argv = sends[0]["argv"]
        self.assertEqual(argv[:3], ["send", "--no-wait", "seat-1"])
        self.assertEqual(argv[3], "--prompt-file")
        self.assertEqual(len(argv), 5)  # the message is in the file, never in argv
        prompt = sends[0]["prompt"]
        self.assertIn("dann-wake: 1 unclaimed message(s) for role dann", prompt)
        self.assertIn("m1", prompt)
        self.assertIn("/home/dann/.local/state/correspondence-drafts/", prompt)
        self.assertIn("do not answer a consent question meant for djbclark", prompt)
        self.assertFalse(os.path.exists(sends[0]["prompt_path"]), "temp prompt file must be removed")
        self.assertEqual(self.fired(), {"m1"})
        last = self.last()
        self.assertEqual((last["exit"], last["unclaimed"], last["woken"], last["ids"]), ("0", "1", "1", "m1"))
        self.assertEqual((last["seat"], last["seat_status_before"]), ("seat-1", "idle"))
        self.assertIn("timestamp", last)
        # a second pass over the same mail sends nothing
        self.assertEqual(self.wake(), 0)
        self.assertEqual(len(self.sends()), 1)
        self.assertEqual(self.last()["status"], "nothing new")

    def test_closed_seat_is_sent_to_and_its_status_is_recorded(self):
        self.set_ls([self.agent("seat-1", "closed")])
        self.push_mail("m1")
        self.assertEqual(self.wake(), 0)
        self.assertEqual(len(self.sends()), 1)
        self.assertEqual(self.last()["seat_status_before"], "closed")

    def test_running_seat_is_held_and_not_fired_then_sent_when_idle(self):
        self.set_ls([self.agent("seat-1", "running")])
        self.push_mail("m1")
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.sends(), [])
        self.assertEqual(self.fired(), set())
        self.assertEqual(self.last()["status"], "held: seat working")
        self.assertEqual(self.last()["seat_status_before"], "running")
        self.set_ls([self.agent("seat-1", "idle")])
        self.assertEqual(self.wake(), 0)
        self.assertEqual(len(self.sends()), 1)
        self.assertEqual(self.fired(), {"m1"})

    def test_no_labelled_seat_fails_and_does_not_fire(self):
        self.set_ls([self.agent("a", "idle", role="lead"), self.agent("b", "idle", role=None),
                     self.agent("c", "idle", archived=True)])
        self.push_mail("m1")
        self.assertEqual(self.wake(), 1)
        self.assertEqual(self.sends(), [])
        self.assertEqual(self.fired(), set())
        self.assertEqual(self.last()["status"], "no seat")
        self.assertEqual(self.last()["seat"], "none")
        # the seat appears: the same mail is retried and sent
        self.set_ls([self.agent("seat-9", "idle")])
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.sends()[0]["argv"][2], "seat-9")

    def test_two_labelled_seats_are_ambiguous(self):
        self.set_ls([self.agent("a", "idle"), self.agent("b", "running")])
        self.push_mail("m1")
        self.assertEqual(self.wake(), 1)
        self.assertEqual(self.sends(), [])
        self.assertEqual(self.fired(), set())
        self.assertEqual(self.last()["status"], "ambiguous seat (2)")

    def test_send_failure_fails_records_only_the_exit_code_and_does_not_fire(self):
        self.set_send_rc(3)
        self.push_mail("m1")
        self.assertEqual(self.wake(), 1)
        self.assertEqual(len(self.sends()), 1)
        self.assertEqual(self.fired(), set())
        self.assertEqual(self.last()["status"], "send failed rc=3")
        with open(os.path.join(self.state, "last.run")) as fh:
            self.assertNotIn("SECRET-DETAIL", fh.read())
        self.set_send_rc(0)
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.fired(), {"m1"})

    def test_nothing_new_exits_zero_and_never_calls_paseo(self):
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.last()["status"], "nothing new")
        self.assertEqual(self.last()["seat"], "none")

    def test_two_mails_make_one_send_naming_both(self):
        self.push_mail("m1", "m2")
        self.assertEqual(self.wake(), 0)
        sends = self.sends()
        self.assertEqual(len(sends), 1)
        self.assertIn("2 unclaimed message(s)", sends[0]["prompt"])
        self.assertIn("m1", sends[0]["prompt"])
        self.assertIn("m2", sends[0]["prompt"])
        self.assertEqual(self.fired(), {"m1", "m2"})

    def test_fired_is_pruned_to_ids_still_in_new(self):
        self.push_mail("m1", "m2")
        self.assertEqual(self.wake(), 0)
        self.drop_mail("m1")
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.fired(), {"m2"})
        self.drop_mail("m2")
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.fired(), set())
        self.assertEqual(len(self.sends()), 1)

    def test_paseo_ls_failure_is_a_failure_not_a_silent_skip(self):
        os.remove(os.path.join(self.paseo_dir, "ls.json"))  # the fake's ls then dies
        self.push_mail("m1")
        self.assertEqual(self.wake(), 1)
        self.assertTrue(self.last()["status"].startswith("paseo ls failed rc="))
        self.assertEqual(self.fired(), set())

    def test_unreachable_origin_fails_once_without_retrying_and_without_a_send(self):
        self.set_git_mode("other")
        self.push_mail("m1")
        self.assertEqual(self.wake(), 1)
        self.assertEqual(self.fetch_count(), 1)  # not a lock-ref error: no retry
        self.assertTrue(self.last()["status"].startswith("fetch failed rc=128"))
        self.assertEqual(self.calls(), [])

    def test_a_lock_ref_race_is_retried_inside_one_pass(self):
        self.set_git_mode("lockref:2")
        self.push_mail("m1")
        self.assertEqual(self.wake(), 0)
        self.assertEqual(self.fetch_count(), 3)
        self.assertEqual(self.fired(), {"m1"})


def per_script(fn):
    """Run a FetchHelper test once against each real script, with fresh fake-git counters."""
    def wrapper(self):
        for name, mod in self.mods.items():
            with self.subTest(script=name):
                for f in ("count", "mode"):
                    p = os.path.join(self.scratch.git_dir, f)
                    if os.path.exists(p):
                        os.remove(p)
                os.makedirs(os.path.dirname(self.scratch.lock), exist_ok=True)
                fn(self, mod)
    wrapper.__name__ = fn.__name__
    return wrapper


class FetchHelper(unittest.TestCase):
    """The shared fetch helper, exercised on both real scripts."""

    def setUp(self):
        self.scratch = Scratch("setUp")
        self.scratch.setUp()
        self.addCleanup(self.scratch.doCleanups)
        s = self.scratch
        patcher = mock.patch.dict(os.environ, {k: s.env[k] for k in (
            "PATH", "REAL_GIT", "FAKE_GIT_DIR", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM")})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.mods = {}
        for name, path in (("dann_wake", DANN_WAKE), ("eve_wake", EVE_WAKE)):
            m = load(path, name)
            m.REPO = s.repo
            m.FETCH_LOCK = s.lock
            m.FETCH_BACKOFF = (5.0, 10.0)
            self.mods[name] = m

    @per_script
    def test_lock_ref_is_retried_with_five_then_ten_seconds(self, mod):
        self.scratch.set_git_mode("lockref:2")
        with mock.patch.object(mod.time, "sleep") as sleep:
            done = mod.fetch_origin_main()
        self.assertEqual(done.returncode, 0)
        self.assertEqual(self.scratch.fetch_count(), 3)
        self.assertEqual([c.args[0] for c in sleep.call_args_list], [5.0, 10.0])

    @per_script
    def test_lock_ref_that_never_clears_stops_after_three_attempts(self, mod):
        self.scratch.set_git_mode("lockref:99")
        with mock.patch.object(mod.time, "sleep"):
            done = mod.fetch_origin_main()
        self.assertEqual(done.returncode, 1)
        self.assertIn("cannot lock ref", done.stderr)
        self.assertEqual(self.scratch.fetch_count(), 3)

    @per_script
    def test_any_other_failure_fails_at_once(self, mod):
        self.scratch.set_git_mode("other")
        with mock.patch.object(mod.time, "sleep") as sleep:
            done = mod.fetch_origin_main()
        self.assertEqual(done.returncode, 128)
        self.assertEqual(self.scratch.fetch_count(), 1)
        sleep.assert_not_called()

    @per_script
    def test_success_needs_no_retry_and_creates_the_lock_directory(self, mod):
        shutil.rmtree(os.path.dirname(self.scratch.lock), ignore_errors=True)
        done = mod.fetch_origin_main()
        self.assertEqual(done.returncode, 0)
        self.assertEqual(self.scratch.fetch_count(), 1)
        self.assertTrue(os.path.isfile(self.scratch.lock))

    @per_script
    def test_a_held_lock_is_waited_for_and_the_fetch_then_runs(self, mod):
        with open(self.scratch.lock, "a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            threading.Timer(0.6, lambda: fcntl.flock(held, fcntl.LOCK_UN)).start()
            begun = time.monotonic()
            done = mod.fetch_origin_main()
            time.sleep(0.1)  # let the timer thread finish before the file closes
        self.assertEqual(done.returncode, 0)
        self.assertGreaterEqual(time.monotonic() - begun, 0.5)
        self.assertEqual(self.scratch.fetch_count(), 1)

    @per_script
    def test_a_lock_that_never_frees_is_a_bounded_failure_not_a_hang(self, mod):
        with open(self.scratch.lock, "a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            with mock.patch.object(mod, "LOCK_WAIT_S", 0.5):
                done = mod.fetch_origin_main()
        self.assertEqual(done.returncode, 124)
        self.assertEqual(self.scratch.fetch_count(), 0)

    @per_script
    def test_the_lock_is_not_held_while_sleeping_between_attempts(self, mod):
        self.scratch.set_git_mode("lockref:1")
        seen = []

        def probe(secs):
            if secs < 1:  # the 0.2 s lock-wait poll, not a backoff sleep between attempts
                return
            with open(self.scratch.lock, "a") as other:
                try:
                    fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    seen.append("free")
                    fcntl.flock(other, fcntl.LOCK_UN)
                except OSError:
                    seen.append("held")

        with mock.patch.object(mod.time, "sleep", side_effect=probe):
            self.assertEqual(mod.fetch_origin_main().returncode, 0)
        self.assertEqual(seen, ["free"])

    @per_script
    def test_the_worst_case_budget_fits_inside_the_units_timeout(self, mod):
        # the fetch phase, plus dann-wake's two paseo calls at 15 s each, stays under TimeoutStartSec=120s
        self.assertLess(mod.FETCH_BUDGET_S + 2 * 15, 120)


class SharedBlock(unittest.TestCase):
    def test_the_fetch_block_is_byte_identical_in_both_scripts(self):
        def block(path):
            with open(path) as fh:
                text = fh.read()
            return text[text.index("# BEGIN shared-fetch"):text.index("# END shared-fetch")]
        self.assertEqual(block(DANN_WAKE), block(EVE_WAKE))


if __name__ == "__main__":
    unittest.main()
