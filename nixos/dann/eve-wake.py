#!/usr/bin/env python3
"""eve-wake — ring Eve's webhook when new mail sits in her mailbox. Never claims, never delivers.

Exit 0: the pass ran and every new mail was woken (or there was none).
Exit 1: the fetch failed, or at least one POST did not get a 2xx — the id stays unfired and the
        next run retries. Silence here means nothing happened, so failures are logged to
        state/last.run and never swallowed.
"""
import json, os, ssl, subprocess, sys, urllib.request, urllib.error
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


def main():
    os.makedirs(STATE, exist_ok=True)
    fired = set()
    if os.path.exists(FIRED):
        with open(FIRED) as fh:
            fired = {line.strip() for line in fh if line.strip()}

    fetch = git("fetch", "--quiet", "origin", "main")
    if fetch.returncode != 0:
        record(1, f"fetch failed rc={fetch.returncode}: {fetch.stderr.strip()[:200]}", 0, 0, [])
        return 1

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
        else:
            failed.append(f"{mid}:{detail}")

    keep = [i for i in ids if i in fired or i in woken]
    with open(FIRED, "w") as fh:
        fh.write("\n".join(sorted(keep)) + ("\n" if keep else ""))
    code = 0 if not failed else 1
    record(code, f"woken={len(woken)} failed={len(failed)}" + (f" [{'; '.join(failed)}]" if failed else ""),
           len(ids), len(woken), woken)
    return code


def record(code, detail, present, woken, ids):
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(LAST, "w") as fh:
        fh.write(f"timestamp={stamp}\nexit={code}\nunclaimed={present}\nwoken={woken}\n"
                 f"ids={','.join(ids) if ids else '-'}\nstatus={detail}\n")


if __name__ == "__main__":
    sys.exit(main())
