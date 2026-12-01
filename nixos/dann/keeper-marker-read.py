#!/usr/bin/env python3
"""keeper-marker-read.py — the keeper's daily assertion about dann.dclark.us.

Runs **on the operator's Mac** (not on the host), read-only end to end, and prints
one PASS/FAIL line per assertion plus the measurements behind it. Exit 0 when every
assertion holds, 1 when one fails, 2 on a usage error.

Why it lives here and not on the host: the OVH credential (`OVH_APPLICATION_KEY` /
`_SECRET` / `OVH_CONSUMER_KEY`) exists only in the **Mac's** `sudo-secretspec`. The
host's sops store carries seven names and none of them is OVH (verified 2026-11-28).
Deploying the credential to the host to run a watcher there would *widen the host's
secret surface for a monitor*, which the lead ruled against on 2026-11-28 — so this
reuses the credential where it already is and adds no second timer.

Nothing secret is printed: the OVH leg parses the response and reports fields
only, and the credential is never in this process's environment except inside the
`sudo-secretspec run` child.

Usage:
    nixos/dann/keeper-marker-read.py                 # human output
    nixos/dann/keeper-marker-read.py --quiet          # only FAIL lines + summary
    nixos/dann/keeper-marker-read.py --no-ovh         # skip the API leg (offline)
    nixos/dann/keeper-marker-read.py --host dann      # override the ssh target

Assertions and where each comes from are listed in `docs/keeper-daily-check.md`.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from datetime import datetime, timezone

OVH_SERVICE_DEFAULT = "vps-825c92cc.vps.ovh.ca"
OVH_API_DEFAULT = os.path.expanduser("~/.agents/skills/ovhcloud-api/scripts/ovh-api.py")

# One shell program, fed to `ssh <host> bash -s` on stdin. Kept to `key=value`
# lines so the Python side never has to parse prose, and to single quotes inside
# so nothing is expanded locally.
REMOTE = r"""
set -u
echo "rev=$(nixos-version --configuration-revision 2>/dev/null || echo unknown)"
echo "uptime_s=$(cut -d. -f1 /proc/uptime)"
echo "load1=$(cut -d' ' -f1 /proc/loadavg)"
echo "mem_avail_mb=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)"
echo "disk_pct=$(df --output=pcent / | tail -1 | tr -dc '0-9')"
echo "disk_total_kb=$(df --output=size / | tail -1 | tr -dc '0-9')"
# The off-host repositories' footprint. Reported every run and NOT a threshold of its own: nothing
# prunes by design (djbclark 2026-11-30), so the number's job is to make growth visible before the
# existing 90% disk assertion is the first thing to notice it.
echo "backup_bytes=$(sudo -n du -sb /var/backups/restic 2>/dev/null | cut -f1)"
echo "failed_system=$(systemctl --failed --no-legend | wc -l)"
echo "failed_user=$(systemctl --user --failed --no-legend 2>/dev/null | wc -l)"
echo "upgrade_result=$(systemctl show nixos-upgrade.service -p Result --value)"
echo "upgrade_exit=$(systemctl show nixos-upgrade.service -p ExecMainStatus --value)"
echo "upgrade_when=$(systemctl show nixos-upgrade.service -p ExecMainExitTimestamp --value)"
echo "pv_exit=$(cat /var/lib/pool-verify/last.exit 2>/dev/null)"
echo "pv_line=$(grep -oE 'PASS: [0-9]+ checks, none failed|FAIL' /var/lib/pool-verify/last 2>/dev/null | head -1)"
echo "pv_ts=$(grep -oE 'pool-verify [0-9T:Z-]+' /var/lib/pool-verify/last 2>/dev/null | head -1)"
echo "tm_line=$(grep -E '^(timestamp|exit|status)=' /home/dann/.local/state/tier1-mirror/last.run 2>/dev/null | tr '\n' ' ')"
echo "chain_sha=$(sha256sum /home/dann/.local/state/handoffs/chains/standalone-a276/SESSION_LOG.md | cut -d' ' -f1)"
echo "mirror_sha=$(sha256sum /home/dann/src/techno-euphora/agents/state/handoffs/standalone-a276/SESSION_LOG.md | cut -d' ' -f1)"
# The same lock the two wake watchers take around their fetch: three writers on one origin/main ref
# otherwise race into `cannot lock ref`. `-w 60` bounds the wait; a lock that never frees fails here.
echo "checkout_fetch=$(mkdir -p /home/dann/.local/state; flock -w 60 /home/dann/.local/state/techno-euphora-fetch.lock git -C /home/dann/src/techno-euphora fetch --quiet origin main 2>&1; echo rc=$?)"
echo "checkout_line=$(git -C /home/dann/src/techno-euphora status --porcelain=v1 -b | head -1)"
echo "checkout_dirty=$(git -C /home/dann/src/techno-euphora status --porcelain=v1 | wc -l)"
echo "checkout_head=$(git -C /home/dann/src/techno-euphora rev-parse --short HEAD)"
echo "checkout_ab=$(git -C /home/dann/src/techno-euphora rev-list --left-right --count main...origin/main 2>/dev/null | tr '\t' '/')"
echo "listeners=$(sudo -n ss -tulpnH 2>/dev/null | wc -l)"
# Only WILDCARD-bound sockets are public. A socket bound to 100.x%tailscale0 or 127.0.0.1 is reachable
# from the tailnet or the host itself, not from the internet — counting it as "public" is how this
# assertion failed on 2026-11-29 while nothing had changed about the public surface.
echo "public_tcp_ports=$(sudo -n ss -tlnH 2>/dev/null | awk '$4 ~ /^(0[.]0[.]0[.]0|\[::\]|[*]):/ {print $4}' | sed 's/.*://' | sort -un | tr '\n' ',')"
echo "udp_41641_accepted=$(sudo -n iptables -S 2>/dev/null | grep -c -- '--dport 41641')"
echo "fw_ssh=$(sudo -n iptables -S 2>/dev/null | grep -c -- '--dport 22 -j nixos-fw-accept')"
echo "eve_wake=$(grep -E '^(timestamp|exit|status)=' /home/dann/.local/state/eve-wake/last.run 2>/dev/null | tr '\n' ' ')"
echo "eve_timer=$(systemctl --user is-active eve-wake.timer 2>/dev/null)"
echo "dann_wake=$(grep -E '^(timestamp|exit|status)=' /home/dann/.local/state/dann-wake/last.run 2>/dev/null | tr '\n' ' ')"
echo "dann_timer=$(systemctl --user is-active dann-wake.timer 2>/dev/null)"
# The off-host copies' published markers (the backup module's `marker.sh`). `<tag>.last` is written
# ONLY on a successful run and is deliberately not blanked by a later failed attempt, so
# "fresh and last exit 0" is the only honest green; the pair is what makes "has not run since
# yesterday" distinguishable from "everything is fine".
for tag in continuity vault; do
  echo "backup_${tag}_last=$(cat /var/lib/dann-backup/${tag}.last 2>/dev/null)"
  echo "backup_${tag}_exit=$(cat /var/lib/dann-backup/${tag}.exit 2>/dev/null)"
done
echo "fw_default_refuse=$(sudo -n iptables -S 2>/dev/null | grep -c -- '-A nixos-fw -j nixos-fw-log-refuse')"
"""


def sh(argv: list[str], stdin: str | None = None) -> tuple[int, str, str]:
    p = subprocess.run(argv, input=stdin, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def read_host(host: str) -> dict[str, str]:
    rc, out, err = sh(
        ["ssh", "-o", "ConnectTimeout=15", "-o", "BatchMode=yes", host, "bash", "-s"],
        stdin=REMOTE,
    )
    if rc != 0:
        print(f"FATAL: ssh {host} bash -s failed rc={rc}: {err.strip()}", file=sys.stderr)
        raise SystemExit(2)
    facts: dict[str, str] = {}
    for line in out.splitlines():
        if "=" in line:
            k, _, v = line.partition("=")
            facts[k] = v
    return facts


# The off-host copies run daily (04:00 and 05:00 UTC on the host) with up to an hour of jitter and a
# bounded retry. 26 h is one window of grace on top of that, and it is a named constant so the
# assertion's label is measured by the same number it prints.
BACKUP_FRESH_HOURS = 26.0

# dann-wake runs every five minutes (+/- 45 s of jitter, and `Persistent`). Twenty minutes is four
# missed passes: a watcher that "exited 0" an hour ago and has not run since is not clean.
DANN_WAKE_FRESH_MIN = 20.0


def exit_clean(line: str) -> bool:
    """True when a watcher's last.run line carries exactly one `exit=` token and it is `exit=0`.

    A second token (a stray `exit=0` inside a status text, say) makes the line ambiguous, so it fails.
    """
    tokens = [w for w in line.split() if w.startswith("exit=")]
    return tokens == ["exit=0"]


def age_hours(stamp: str) -> float | None:
    """Age in hours of an ISO-8601 `...Z` timestamp, or None if it is absent or unparseable.

    None is not "old" and not "fresh": the caller must treat it as unknown, because a stamp this
    function could not read would otherwise pass a `< N` comparison as if it were zero.
    """
    stamp = (stamp or "").strip()
    if not stamp:
        return None
    try:
        when = datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        return None
    return (datetime.now(timezone.utc) - when).total_seconds() / 3600.0


# Runs ON THE HOST through `sudo-secretspec run`, so the credential values exist only in that child's
# environment and this program's memory. It prints the OUTCOME only — never a token, never Google's error
# body (request-derived text can echo the request).
GMAIL_PROBE = r"""
import json, os, sys, urllib.parse, urllib.request

def secret(path):
    with open(path) as fh:
        return fh.read().strip()

try:
    cid = secret("/run/secrets/GMAIL_OAUTH_CLIENT_ID")
    csec = secret("/run/secrets/GMAIL_OAUTH_CLIENT_SECRET")
    rtok = os.environ["GMAIL_OAUTH_REFRESH_TOKEN"]
except (OSError, KeyError) as exc:
    print("refresh=missing what=%s" % type(exc).__name__)
    sys.exit(0)

body = urllib.parse.urlencode({
    "client_id": cid, "client_secret": csec,
    "refresh_token": rtok, "grant_type": "refresh_token",
}).encode()
req = urllib.request.Request(
    "https://oauth2.googleapis.com/token", data=body,
    headers={"Content-Type": "application/x-www-form-urlencoded"},
)
try:
    with urllib.request.urlopen(req, timeout=25) as resp:
        payload = json.load(resp)
    print("refresh=ok http=%s access=%s expires_in=%s expires_field=%s" % (
        resp.status, bool(payload.get("access_token")),
        payload.get("expires_in"), "refresh_token_expires_in" in payload))
except urllib.error.HTTPError as exc:
    try:
        klass = json.load(exc).get("error", "unknown")
    except Exception:
        klass = "unparseable"
    print("refresh=failed http=%s error=%s" % (exc.code, klass))
except Exception as exc:
    print("refresh=failed transport=%s" % type(exc).__name__)
"""


def gmail_refresh(host: str) -> dict[str, str]:
    """One real refresh exchange on the host; outcome fields only, no value leaves the child."""
    rc, out, _err = sh(
        ["ssh", "-o", "ConnectTimeout=15", "-o", "BatchMode=yes", host,
         'sudo -n sudo-secretspec run --reason "keeper daily read: prove the Gmail refresh token still '
         'exchanges (outcome only)" -- python3 -'],
        stdin=GMAIL_PROBE,
    )
    facts: dict[str, str] = {}
    for line in out.splitlines():
        for token in line.split():
            if "=" in token:
                k, _, v = token.partition("=")
                facts[k] = v
    if rc != 0:
        facts.setdefault("refresh", "broker-failed")
    return facts


def ovh_get(api: str, reason: str, path: str) -> dict | list | None:
    """One read-only OVH call inside sudo-secretspec run; returns parsed JSON or None."""
    rc, out, err = sh(
        ["sudo-secretspec", "run", "--reason", reason, "--", sys.executable, api, "GET", path]
    )
    if rc != 0:
        print(f"OVH {path}: rc={rc} {err.strip()[:200]}", file=sys.stderr)
        return None
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        print(f"OVH {path}: unparseable response", file=sys.stderr)
        return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="dann")
    ap.add_argument("--ovh-api", default=OVH_API_DEFAULT)
    ap.add_argument("--ovh-service", default=OVH_SERVICE_DEFAULT)
    ap.add_argument("--site-dann", default=os.path.expanduser("~/ops/site-dann"),
                    help="local clone used to read the deploy-dann branch head")
    ap.add_argument("--fetch", action="store_true",
                    help="refresh the local deploy-dann ref before comparing (read-only, no branch writes)")
    ap.add_argument("--no-ovh", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    checks: list[tuple[bool, str, str]] = []  # (ok, name, detail)

    def check(ok: bool, name: str, detail: str) -> None:
        checks.append((ok, name, detail))

    if args.fetch:
        sh(["git", "-C", args.site_dann, "fetch", "-q", "origin", "deploy-dann"])
    rc, out, _ = sh(["git", "-C", args.site_dann, "rev-parse", "--short", "origin/deploy-dann"])
    deploy_head = out.strip() if rc == 0 and out.strip() else "unknown"

    f = read_host(args.host)

    rev = f.get("rev", "unknown")
    check(rev not in ("", "unknown"), "host revision readable", f"rev={rev[:12]}")
    check(
        deploy_head != "unknown" and rev.startswith(deploy_head),
        "host runs deploy-dann head",
        f"rev={rev[:7]} deploy-dann={deploy_head}" + ("" if args.fetch else " (local ref; --fetch to refresh)"),
    )
    try:
        uptime_days = int(f.get("uptime_s", "0")) / 86400
    except ValueError:
        uptime_days = 0.0
    check(True, "uptime / load / memory", f"{uptime_days:.1f}d load={f.get('load1')} mem_avail={f.get('mem_avail_mb')}MB")
    try:
        disk = int(f.get("disk_pct", "100"))
    except ValueError:
        disk = 100
    backup_bytes = int(f.get("backup_bytes") or 0)
    total_kb = int(f.get("disk_total_kb") or 0)
    backup_pct = (backup_bytes / (total_kb * 1024) * 100) if total_kb else None
    check(
        disk < 90,
        "disk under 90%",
        f"root={disk}%"
        + (f" backups={backup_bytes / 1e6:.1f}MB ({backup_pct:.2f}% of the filesystem)" if backup_pct is not None else ""),
    )
    check(f.get("failed_system", "1") == "0", "no failed system units", f"count={f.get('failed_system')}")
    check(f.get("failed_user", "1") == "0", "no failed user units", f"count={f.get('failed_user')}")
    check(
        f.get("upgrade_result") == "success" and f.get("upgrade_exit") == "0",
        "nixos-upgrade.timer succeeded",
        f"result={f.get('upgrade_result')} exit={f.get('upgrade_exit')} at={f.get('upgrade_when')}",
    )
    pv_text = f.get("pv_line") or ""
    pv_n = "".join(ch for ch in pv_text.split(":")[1].split(" ")[1]) if "checks" in pv_text else ""
    check(
        f.get("pv_exit") == "0" and pv_text.startswith("PASS"),
        f"pool-verify PASS ({pv_n or '?'} checks)",
        f"{f.get('pv_ts')} {f.get('pv_line')} exit={f.get('pv_exit')}",
    )
    tm = f.get("tm_line", "")
    check(
        "exit=0" in tm and "status=" in tm,
        "tier1-mirror ran clean",
        tm.strip() or "no last.run",
    )
    chain_sha, mirror_sha = f.get("chain_sha", ""), f.get("mirror_sha", "")
    check(
        bool(chain_sha) and chain_sha == mirror_sha,
        "Tier 1 live file == repo mirror",
        f"sha256={chain_sha[:16]}…" if chain_sha == mirror_sha else f"live={chain_sha[:16]}… mirror={mirror_sha[:16]}…",
    )
    # The checkout assertion fetches first: comparing against a stale origin/main ref is how this
    # reported PASS while the host was 33 commits behind (found 2026-11-29). A fetch that fails is
    # itself a FAIL — it is what the mirror timer needs in order to push.
    #
    # But `behind > 0` is NOT a failure (found the same day, the other way round): main moves every
    # time anyone pushes, and the host checkout is only a reading copy — the Tier 1 mirror works from
    # its own detached worktree cut from origin/main, so a checkout that lags by a few commits is the
    # normal state between pushes, not drift. Failing on it produced a red line after every push, and
    # a watcher that cries on normal state teaches its reader to ignore it. What IS abnormal is a
    # dirty tree or a local commit the host did not push (`ahead > 0`), so those are what fail.
    fetch = f.get("checkout_fetch", "")
    ahead_behind = f.get("checkout_ab", "")
    ahead = behind = None
    if "/" in ahead_behind:
        ahead_s, _, behind_s = ahead_behind.partition("/")
        ahead = int(ahead_s) if ahead_s.isdigit() else None
        behind = int(behind_s) if behind_s.isdigit() else None
    check(
        "rc=0" in fetch,
        "host checkout can reach origin (fetch works)",
        fetch.strip() or "no output",
    )
    dirty = f.get("checkout_dirty", "?")
    check(
        f.get("checkout_line", "").startswith("## main...origin/main") and ahead == 0 and dirty == "0",
        "host checkout clean and nothing unpushed (behind is normal)",
        f"ahead/behind={ahead_behind or '?'} dirty_paths={dirty} head={f.get('checkout_head')}",
    )
    # A real exchange, not a presence check: presence passes all week and keeps passing after the token
    # dies. Google answers 400 invalid_grant for a revoked or expired token and 401 unauthorized_client for
    # a client pair that does not match, so this turns a silent death into a red line on the day.
    g = gmail_refresh(args.host)
    check(
        g.get("refresh") == "ok" and g.get("access") == "True",
        "Gmail refresh token still exchanges (real refresh)",
        f"refresh={g.get('refresh')} http={g.get('http')} access={g.get('access')} "
        f"expires_in={g.get('expires_in')} expires_field={g.get('expires_in_field')}"
        + (f" error={g.get('error')}" if g.get("error") else "")
        + (f" what={g.get('what')}" if g.get("what") else "")
        + (f" transport={g.get('transport')}" if g.get("transport") else ""),
    )
    eve = f.get("eve_wake", "")
    check(
        exit_clean(eve),
        "eve-wake watcher last pass clean",
        eve.strip() or "no last.run (watcher never ran)",
    )
    check(
        f.get("eve_timer") == "active",
        "eve-wake.timer active",
        f"is-active={f.get('eve_timer')}",
    )
    # dann-wake, unlike eve-wake's check above, also asserts the pass is recent: a held pass
    # (`status=held: seat working`) exits 0 by design and counts as clean, but a stale last.run does not.
    dw = f.get("dann_wake", "")
    dw_stamp = next((w[len("timestamp="):] for w in dw.split() if w.startswith("timestamp=")), "")
    dw_age = age_hours(dw_stamp)
    check(
        exit_clean(dw) and dw_age is not None and dw_age * 60 < DANN_WAKE_FRESH_MIN,
        f"dann-wake watcher last pass clean and fresh (<{DANN_WAKE_FRESH_MIN:g}min)",
        (dw.strip() or "no last.run (watcher never ran)")
        + ("" if dw_age is None else f" age={dw_age * 60:.0f}min"),
    )
    check(
        f.get("dann_timer") == "active",
        "dann-wake.timer active",
        f"is-active={f.get('dann_timer')}",
    )
    ports = f.get("public_tcp_ports", "").strip(",")
    check(
        ports in ("22", ""),
        "public TCP surface is sshd:22 only",
        f"public_tcp_ports={ports or 'none'}",
    )
    # Tailscale's own chain used to ACCEPT 41641 ahead of nixos-fw (found 2026-11-29), so "no public
    # UDP" is now asserted from the filter rules rather than from the socket list.
    check(
        f.get("udp_41641_accepted", "1") == "0",
        "nothing ACCEPTs UDP 41641 (no direct-WireGuard inbound)",
        f"41641_accept_rules={f.get('udp_41641_accepted')}",
    )
    check(
        f.get("fw_ssh", "0") == "1" and f.get("fw_default_refuse", "0") >= "1",
        "iptables-legacy firewall active (ssh allowed, default refuse)",
        f"ssh_rule={f.get('fw_ssh')} refuse_rule={f.get('fw_default_refuse')}",
    )

    if not args.no_ovh:
        svc = args.ovh_service
        info = ovh_get(args.ovh_api, "read-only: keeper marker read — VPS state", f"/vps/{svc}")
        backup = ovh_get(args.ovh_api, "read-only: keeper marker read — automated backup", f"/vps/{svc}/automatedBackup")
        svc_info = ovh_get(args.ovh_api, "read-only: keeper marker read — renewal state", f"/vps/{svc}/serviceInfos")

        if isinstance(info, dict):
            check(
                info.get("state") == "running" and info.get("lockStatus", {}).get("locked") is False,
                "OVH: VPS running and unlocked",
                f"state={info.get('state')} locked={info.get('lockStatus', {}).get('locked')}",
            )
            model = info.get("model", {}) or {}
            check(
                info.get("vcore") == 6 and info.get("memoryLimit") == 12288 and model.get("disk") == 100,
                "OVH: hardware matches the plan (6 vCore / 12 GB / 100 GB)",
                f"vcore={info.get('vcore')} mem={info.get('memoryLimit')} disk={model.get('disk')}",
            )
        else:
            check(False, "OVH: VPS state readable", "call failed")

        if isinstance(backup, dict):
            check(
                backup.get("state") == "enabled" and backup.get("rotation") == 1,
                "OVH: daily automated backup enabled (one restore point)",
                f"state={backup.get('state')} rotation={backup.get('rotation')} at={backup.get('schedule')}",
            )
        else:
            check(False, "OVH: automated backup readable", "call failed")

        if isinstance(svc_info, dict):
            exp = svc_info.get("expiration") or ""
            renew = svc_info.get("renew", {}) or {}
            days_left = None
            try:
                exp_dt = datetime.strptime(exp, "%Y-%m-%d").replace(tzinfo=timezone.utc)
                days_left = (exp_dt - datetime.now(timezone.utc)).days
            except ValueError:
                pass
            check(
                svc_info.get("status") == "ok"
                and renew.get("automatic") is True
                and renew.get("deleteAtExpiration") is False,
                "OVH: service ok, auto-renews, not scheduled for deletion",
                f"status={svc_info.get('status')} expiration={exp} ({days_left} d) automatic={renew.get('automatic')}",
            )
            # djbclark, 2026-12-01: "If ovh does get auto renewed we do not need to warn about it in the
            # future unless it actually goes down." On the expiry day OVH keeps the old date for hours
            # while the automatic renewal posts (seen 12:11Z and 14:08Z that day, days_left=-1,
            # status ok). So a past date is NOT a warning while the service is still `ok` and set to
            # auto-renew. It fails only when the service has really lapsed (status not ok), and the
            # VPS-running check above catches the box itself going down.
            renewing = svc_info.get("status") == "ok" and renew.get("automatic") is True
            check(
                days_left is None or days_left >= 0 or renewing,
                "OVH: not lapsed (past date + status ok + auto-renew = renewal pending)",
                f"expiration={exp} days_left={days_left} status={svc_info.get('status')}",
            )
            # The renewal *working* is the assertion that matters; a pushed-out
            # expiration is the only evidence of it the API offers.
            check(
                days_left is not None and -35 < days_left <= 40,
                "OVH: expiry within the renewal grace window (-35..40 days; does NOT prove a renewal posted)",
                f"expiration={exp} days_left={days_left}",
            )
        else:
            check(False, "OVH: renewal state readable", "call failed")

    # ── the off-host copies, and why these two assertions are worth more than the rest ──────────
    # Dann 9's instruction, 2026-11-29: the freshness assertion "rides in the same commit that arms
    # them", because a green read over a backup that never ran is a worse lie than a missing backup
    # — it looks like evidence. A `.last` only advances on success, and the timer is daily, so the
    # threshold is 26 h: one window of grace for a slow retry, and nothing beyond it.
    for tag, calendar in (("continuity", "04:00"), ("vault", "05:00")):
        last = f.get(f"backup_{tag}_last", "").strip()
        last_exit = f.get(f"backup_{tag}_exit", "").strip()
        age = age_hours(last)
        check(
            last_exit == "0" and age is not None and age < BACKUP_FRESH_HOURS,
            f"off-host copy: {tag} last success fresh (<{BACKUP_FRESH_HOURS:g}h) and exit 0",
            f"last={last or 'never'}"
            f" age={f'{age:.1f}h' if age is not None else 'unknown'}"
            f" exit={last_exit or 'none'} (daily at {calendar}Z)",
        )

    failed = [c for c in checks if not c[0]]
    if not args.quiet or failed:
        width = max(len(c[1]) for c in checks)
        for ok, name, detail in checks:
            print(f"{'PASS' if ok else 'FAIL'}  {name:<{width}}  {detail}")
    print(
        f"=== {'PASS' if not failed else 'FAIL'}: {len(checks)} checks, {len(failed)} failed  "
        f"({datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')})"
    )
    return 0 if not failed else 1


if __name__ == "__main__":
    raise SystemExit(main())
