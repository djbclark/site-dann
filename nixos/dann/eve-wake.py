#!/usr/bin/env python3
"""eve-wake — ring Eve's webhook when new mail sits in her mailbox. Never claims, never delivers.

Exit 0: the pass ran and every new mail was woken (or there was none).
Exit 1: the fetch failed, or at least one POST did not get a 2xx — the id stays unfired and the
        next run retries. Silence here means nothing happened, so failures are logged to
        state/last.run and never swallowed.
"""
import fcntl, json, os, re, ssl, subprocess, sys, tempfile, time, urllib.request, urllib.error
from datetime import datetime, timezone

# Paths are overridable so the script can be exercised off the host (a dry run against a scratch
# state dir and a local HTTP listener) instead of being trusted because it looks right.
REPO = os.environ.get("EVE_WAKE_REPO", "/home/dann/src/techno-euphora")
BOX = "agents/comm/mailboxes/eve/new"
SECRETS = os.environ.get("EVE_WAKE_SECRETS", "/run/secrets")
STATE = os.environ.get("EVE_WAKE_STATE", os.path.expanduser("~/.local/state/eve-wake"))
FIRED = os.path.join(STATE, "fired")
LAST = os.path.join(STATE, "last.run")
DEADLINE_S = 30


def git(*args):
    return subprocess.run(["git", "-C", REPO, *args], capture_output=True, text=True)


# BEGIN shared-fetch (byte-identical in eve-wake.py and dann-wake.py; a test asserts it)
# Three writers fetch `origin main` in the same checkout: this watcher, its sibling and the keeper's
# daily read. Two fetches racing on refs/remotes/origin/main fail with `cannot lock ref`, so every
# fetch takes one exclusive flock, held only around the fetch itself. That one error, and only that
# one, is retried (3 attempts, sleeping 5 s then 10 s between them, outside the lock); any other
# failure fails at once. The whole phase is capped at FETCH_BUDGET_S, well inside either unit's
# TimeoutStartSec.
FETCH_LOCK = os.environ.get("TE_FETCH_LOCK", "/home/dann/.local/state/techno-euphora-fetch.lock")
FETCH_BACKOFF = tuple(float(x) for x in os.environ.get("TE_FETCH_BACKOFF", "5,10").split(","))
FETCH_BUDGET_S = 80.0  # the whole fetch phase: lock waits, fetches and sleeps
FETCH_TRY_S = 20.0     # one `git fetch`
LOCK_WAIT_S = 10.0     # one wait for the lock
LOCK_REF_ERROR = "cannot lock ref"
RETRYABLE = (LOCK_REF_ERROR, "fetch lock busy")  # a busy lock is the same race, seen from outside git


def _fetch_once(remaining):
    """One flock-guarded `git fetch`. Returns a CompletedProcess; a timeout or busy lock is rc 124."""
    begun = time.monotonic()
    os.makedirs(os.path.dirname(FETCH_LOCK), exist_ok=True)
    cmd = ["git", "-C", REPO, "fetch", "--quiet", "origin", "main"]
    with open(FETCH_LOCK, "a") as lock:
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if time.monotonic() - begun >= min(LOCK_WAIT_S, remaining):
                    return subprocess.CompletedProcess(cmd, 124, "", "fetch lock busy")
                time.sleep(0.2)
        try:
            return subprocess.run(cmd, capture_output=True, text=True,
                                  timeout=max(1.0, min(FETCH_TRY_S, remaining - (time.monotonic() - begun))))
        except subprocess.TimeoutExpired:
            return subprocess.CompletedProcess(cmd, 124, "", "git fetch timed out")


def fetch_origin_main():
    start = time.monotonic()
    tries = len(FETCH_BACKOFF) + 1
    for n in range(tries):
        done = _fetch_once(max(1.0, FETCH_BUDGET_S - (time.monotonic() - start)))
        if done.returncode == 0 or not any(e in (done.stderr or "") for e in RETRYABLE):
            return done
        if n == tries - 1 or time.monotonic() - start + FETCH_BACKOFF[n] >= FETCH_BUDGET_S:
            return done
        time.sleep(FETCH_BACKOFF[n])
    return done


def scrub(text, limit=200):
    """Fetch stderr for last.run: no URLs, no `user:pass@`, one line. The keeper prints last.run on the
    Mac, and an `origin` URL that embeds a token can come back inside git's error text."""
    text = re.sub(r"[^\s/@:]+:[^\s/@]+@", "<redacted>@", text or "")
    text = re.sub(r"\w+://\S+", "<url>", text)
    return " ".join(text.split())[:limit]
# END shared-fetch


def read_secret(name):
    path = os.path.join(SECRETS, name)
    with open(path) as fh:
        return fh.read().strip()


def post(url, key, payload):
    """One POST, no proxy, no redirect, system trust store. Returns (ok, detail-by-kind-only)."""
    headers = {"Content-Type": "application/json", "User-Agent": "eve-wake/1"}
    if key:
        headers["Authorization"] = f"Bearer {key}"
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), method="POST", headers=headers)

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *a, **kw):
            return None

    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}),
        urllib.request.HTTPSHandler(context=ssl.create_default_context()),
        NoRedirect())
    try:
        with opener.open(req, timeout=DEADLINE_S) as resp:
            return resp.status in range(200, 300), f"HTTP {resp.status}"
    except urllib.error.HTTPError as e:
        return False, f"HTTP {e.code}"
    except Exception as e:  # noqa: BLE001 — an exception's text can quote the URL, which is a secret
        return False, type(e).__name__


def subject_of(name):
    out = git("show", f"origin/main:{BOX}/{name}").stdout
    sender, subject = "eve", ""
    for line in out.splitlines()[:12]:
        if line.startswith("from: "):
            sender = line[6:].strip()
        elif line.startswith("subject: "):
            subject = line[9:].strip()
    return sender, subject


def write_fired(keep):
    """Atomic: a temp file in STATE, then os.replace, so a kill mid-write cannot empty `fired`."""
    fd, tmp = tempfile.mkstemp(prefix="fired-", dir=STATE)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("\n".join(sorted(keep)) + ("\n" if keep else ""))
        os.replace(tmp, FIRED)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main():
    os.makedirs(STATE, exist_ok=True)
    fired = set()
    if os.path.exists(FIRED):
        with open(FIRED) as fh:
            fired = {line.strip() for line in fh if line.strip()}

    fetch = fetch_origin_main()
    if fetch.returncode != 0:
        record(1, f"fetch failed rc={fetch.returncode}: {scrub(fetch.stderr)}", 0, 0, [])
        return 1

    if git("rev-parse", "--verify", "-q", "origin/main").returncode != 0:
        record(1, "origin/main missing after fetch", 0, 0, [])  # a fetch-class failure, not an empty box
        return 1
    # An empty mailbox has no tree, so a failing ls-tree on an existing origin/main reads as empty.
    listing = git("ls-tree", "--name-only", f"origin/main:{BOX}/")
    names = [n.strip() for n in listing.stdout.splitlines() if n.strip().endswith(".md")]
    ids = [n[:-3] for n in names]
    # Only ids that are still unclaimed can be new; once Eve claims one it leaves new/ and this
    # set shrinks, so `fired` is rewritten from scratch each run and cannot grow without bound.
    todo = [i for i in ids if i not in fired]

    if not todo:
        record(0, "nothing new", len(ids), 0, [])
        return 0

    url = read_secret("EVE_WEBHOOK_URL")
    key = read_secret("EVE_WEBHOOK_KEY")
    woken, failed = [], []
    for mid in todo:
        sender, subject = subject_of(f"{mid}.md")
        ok, detail = post(url, key, {"from": sender, "id": mid, "re": "", "nonce": "",
                                     "text": f"new mail in eve/new: {subject}"[:200]})
        if ok:
            woken.append(mid)
            # Written after each POST, not once at the end: a pass the unit's timeout kills between
            # two POSTs must not ring the ones already rung again on the next pass.
            write_fired([i for i in ids if i in fired or i in woken])
        else:
            failed.append(f"{mid}:{detail}")

    write_fired([i for i in ids if i in fired or i in woken])
    code = 0 if not failed else 1
    record(code, f"woken={len(woken)} failed={len(failed)}" + (f" [{'; '.join(failed)}]" if failed else ""),
           len(ids), len(woken), woken)
    return code


def record(code, detail, present, woken, ids):
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    # One line per field: a newline in `detail` (git's multi-line stderr) would otherwise add lines the
    # keeper's grep could take for `exit=`, `timestamp=` or `status=`.
    detail = " ".join(str(detail).split())
    with open(LAST, "w") as fh:
        fh.write(f"timestamp={stamp}\nexit={code}\nunclaimed={present}\nwoken={woken}\n"
                 f"ids={','.join(ids) if ids else '-'}\nstatus={detail}\n")


if __name__ == "__main__":
    sys.exit(main())
