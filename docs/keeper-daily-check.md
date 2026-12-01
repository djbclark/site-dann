# The keeper's daily marker read

One command, twenty-six assertions, one exit status (the table below groups a few pairs into
one row, so rows and assertions do not count the same):

```bash
<site-dann>/nixos/dann/keeper-marker-read.py            # --fetch to refresh deploy-dann first
```

Exit `0` = everything holds. Exit `1` = at least one `FAIL` line, and the failing line says which
measurement broke. Exit `2` = the host was unreachable, so nothing is being asserted at all — read
that as "unknown", never as "fine".

## Where it runs, and why it is not on the host

**It runs on the operator's Mac.** The OVH credential (`OVH_APPLICATION_KEY`,
`OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`, `OVH_ENDPOINT`) exists only in the Mac's
`sudo-secretspec`. The host's sops store publishes seven names — `GITHUB_TOKEN`,
`GMAIL_OAUTH_CLIENT_ID`, `GMAIL_OAUTH_CLIENT_SECRET`, `OPENCODE_GO_API_KEY_DJBCLARK`,
`OPENCODE_GO_API_KEY_TECHNOEUPHORA`, `CLINE_API_KEY`, `CLINE_PASS_KEY_2_TE` — and **none of them is
OVH** (verified on the host 2026-11-28, `ls /run/secrets`).

So a host-side OVH watcher would have to deploy a new credential to a public box to run a monitor.
The lead ruled against exactly that on 2026-11-28: *"yes ONLY if it reuses the OVH credential that
is already on the host and adds no new secret … if it turns out to need a new secret, stop."* It did
turn out to need one, so the assertion moved to where the credential already is and **no second
timer was created** — this folds into the read the keeper already performs.

## What it asserts

| # | Assertion | Source |
| --- | --- | --- |
| 1 | Host revision matches the `deploy-dann` head | `nixos-version --configuration-revision` vs local `origin/deploy-dann` |
| 2 | Uptime, load, available memory reported | `/proc` |
| 3 | Root filesystem under 90% — and the off-host repositories' footprint, reported with it | `df` + `du -sb /var/backups/restic` |
| 4 | No failed system or user units | `systemctl --failed` |
| 5 | `nixos-upgrade.timer` last run succeeded | `systemctl show nixos-upgrade.service -p Result -p ExecMainStatus` |
| 6 | `pool-verify` PASS 18/18 | `/var/lib/pool-verify/last{,.exit}` |
| 7 | `tier1-mirror` ran clean | `~/.local/state/tier1-mirror/last.run` |
| 8 | The Tier 1 live file is byte-identical to the repo mirror | sha256 of both files |
| 9 | The host checkout can reach its origin at all (the fetch the mirror needs) | `git fetch origin main` |
| 10 | The host checkout is **clean** (`status --porcelain` empty), **nothing is unpushed** (`ahead == 0`), and the branch line has not diverged; being behind is normal and only reported | `git status --porcelain[=-v1]` + `git rev-list --left-right --count` |
| 11 | The Gmail **refresh token still exchanges** — a real POST to Google's token endpoint, on the host, through the broker | `oauth2.googleapis.com/token` via one `sudo-secretspec run` child |
| 12 | The `eve-wake` watcher's last pass exited 0 | `~/.local/state/eve-wake/last.run` |
| 13 | `eve-wake.timer` is active | `systemctl --user is-active eve-wake.timer` |
| 14 | The only **wildcard-bound** TCP port is 22 (tailnet- and loopback-bound sockets are not public) | `ss -tlnH`, address column filtered to `0.0.0.0`/`[::]`/`*` |
| 15 | No filter rule ACCEPTs UDP 41641, i.e. no direct-WireGuard **inbound** | `iptables -S \| grep -c -- '--dport 41641'` |
| 16 | The firewall is active and allows ssh with a default-refuse rule | `iptables -S` (`nixos-fw`) |
| 17 | OVH: VPS `running`, unlocked, 6 vCore / 12 GB / 100 GB | `GET /vps/<service>` |
| 18 | OVH: `automatedBackup` `enabled`, `rotation: 1`, daily 05:07 | `GET /vps/<service>/automatedBackup` |
| 19 | OVH: service `status: ok`, `renew.automatic`, not `deleteAtExpiration`, not lapsed (a past date while `ok` + auto-renew is a pending renewal, not a warning: djbclark 2026-12-01) | `GET /vps/<service>/serviceInfos` |
| 20 | OVH: expiry sits on a ~1 month cycle, i.e. it *renewed* rather than lapsed | derived from `expiration` |
| 21 | **Off-host copy: `continuity` last success under 26 h old and its last exit 0** | `/var/lib/dann-backup/continuity.{last,exit}` |
| 22 | **Off-host copy: `vault` last success under 26 h old and its last exit 0** | `/var/lib/dann-backup/vault.{last,exit}` |
| 27 | The `dann-wake` watcher's last pass exited 0 **and is under 20 minutes old** (`held: seat working` and `held: seat status=initializing` count as clean, `error`/unknown holds do not; a stale `last.run` does not) | `~/.local/state/dann-wake/last.run` |
| 28 | `dann-wake.timer` is active | `systemctl --user is-active dann-wake.timer` |

Rows 23-26 are not tabulated yet; the read's own count is the authority (`=== PASS: N checks`). With
`dann-wake` it goes from 26 to 28 checks.

**Why the last two assertions exist, and why they landed in the arming commit (2026-11-29).** Dann
9's instruction was that the freshness assertion "rides in the same commit that arms them", because a
green read over a backup that never ran is a worse lie than a missing backup — it looks like evidence.
Two properties make the assertion honest: `.last` is written **only** on a successful run and is
deliberately **not** blanked by a later failed attempt (`marker.sh`), so "fresh *and* exit 0" is the
only combination that means the copy is good; and the threshold is **26 h** — one daily window
(04:00/05:00 UTC) plus jitter and a retry — written as `BACKUP_FRESH_HOURS` so the label and the
comparison cannot drift apart. A missing or unparseable stamp is **unknown**, never "fresh":
`age_hours()` returns `None` and the assertion fails, which is the same rule the rest of this file
follows.

**Why the backup footprint rides on the disk line and is not its own assertion (2026-11-30).** Nothing prunes:
`pruneOpts = [ ]` is deliberate, and the off-host retention job the design describes does not exist, so the
repositories grow by roughly one daily snapshot for ever — ~29 MB a day for `continuity` when this was written.
djbclark's choice was to leave it unpruned until the NixOS + Incus rebuild, which changes the target anyway, and
to **carry a growth line rather than build a threshold**. So the number is printed every run and the only
threshold stays the 90% one: a second assertion here would fire on a normal state (growth is expected) and teach
its reader to ignore the line that matters. The stated risk this accepts: at this rate the disk is years from
full, but nothing would flag a sudden acceleration except the 90% assertion itself — so if the number ever looks
wrong, that is the moment to decide retention, not later.

Item 24 is the one that cost a wrong read once. A monthly plan's `expiration` is not a warning: it
is the billing period. What is worth asserting is that the date **moved** — on 2026-11-28 it read
`2026-12-01` where the install-time value was `2026-11-24`, which is the only evidence the API
offers that automatic renewal actually happened.

The lead's phrasing of why, kept verbatim because it is the whole argument (2026-11-28): *"'the date
moved by about a month' is evidence of renewal; 'the date is in the future' is evidence of
nothing."*

## What makes it safe to run unattended

1. **GET only.** `ovh-api.py` refuses any non-GET method unless `--allow-write` is passed, and
   refuses billable paths as well — that guard is in code, not in a comment.
2. **The credential never enters this process.** The OVH leg is a child of
   `sudo-secretspec run --reason "read-only: …"`, so the values exist only inside that child, and
   the script prints parsed fields rather than a response body.
3. **Nothing on the host is written.** Every host-side command is a read; the only write anywhere is
   `git fetch` on the local clone, and only behind the `--fetch` opt-in (it moves `origin/*` refs and
   nothing else).
4. **It can fail.** Proven deliberately on 2026-11-28 by pointing `--ovh-service` at a nonexistent
   service: three `FAIL` lines and exit `1`. A watcher that cannot fail is decoration.

> **Invariant on edit (lead, 2026-11-28): keep both properties.** Exit `2` when the host is
> unreachable so "unknown" cannot read as fine, and a deliberate proof that the script does fail.
> Either one lost turns this back into a script that prints reassuring lines.
>
> **And if a future assertion seems to need a credential on the host, that is a stop-and-ask, never
> a deployment.** The reason this design has no new secret is that the premise was checked rather
> than complied with.

**Why item 12 fetches first, and why behind is not a failure (both found 2026-11-29).** The assertion used to read
`git status --porcelain=v1 -b` and call a clean tree "level with origin" — while the host checkout was
**33 commits behind**, because the `origin/main` ref was stale. It reported PASS, which is the failure
mode these assertions exist to prevent. It now fetches, then compares
`git rev-list --left-right --count main...origin/main` — then failed on `behind > 0`, which was wrong in the
other direction: `main` moves on every push and the host checkout is only a reading copy (the Tier 1
mirror works from its own detached worktree cut from `origin/main`), so lagging by a few commits is the
normal state between pushes. That version printed a red line after every push, and a watcher that cries
on normal state teaches its reader to ignore it. It now fails on a **dirty tree** or **`ahead > 0`** (a
host commit nobody pushed) and merely reports `behind`. A failed fetch stays its own FAIL, because that
fetch is what the mirror timer needs in order to push.

**Why item 15 says "wildcard-bound", and why item 16 exists (both 2026-11-29).** The old assertion counted
every listening socket, so once Tailscale was up it failed on sockets bound to `100.98.49.31%tailscale0` and
`[::]` loopback-side ports — none of them reachable from the internet. Tightening it to wildcard-bound TCP
alone then exposed the real gap the previous *report* had missed: `nixos-fw` had no 41641 rule, but
tailscaled's own `ts-input` chain is jumped **before** `nixos-fw` and ACCEPTed UDP 41641. So "no public UDP"
is now asserted from the filter rules (item 16) rather than inferred from the socket list. Current ruling
(Dann 8, 2026-11-29): this state *is* the target — no inbound 41641, outbound-initiated direct paths still
form, DERP as fallback; relay-only is explicitly not wanted.

**Why item 13 is an exchange and not a presence check (added 2026-11-29).** A presence check — "the secret
exists" — passes all week and keeps passing after the token dies, which is the failure mode this whole file
exists to prevent. The assertion therefore performs a real `refresh_token` exchange on the host, inside one
`sudo-secretspec run` child, and reports only the outcome: `refresh=ok http=200 access=True`. It prints no token
and no Google error body, because request-derived text can echo the request.

It earned its keep on its **first run** by failing: `refresh=failed http=401 error=unauthorized_client`, because
the host's sops still held the *old* client pair while the token belonged to the newly published client. That is
a defect no presence check could see. And its failure path was proved deliberately by exchanging a deliberately
bogus token: `refresh=failed http=400 error=invalid_grant`.

`expires_field` in that line is the mechanical answer to "did publishing work": `None`/absent means Google issued
no `refresh_token_expires_in`, so the token does not expire.

## What it deliberately does not do

1. **No history.** One point in time. A daily `FAIL` is the signal; the script keeps no log of its
   own on purpose, because the durable record is the message the keeper sends when something breaks.
2. **No restore drill.** Restoring the OVH backup overwrites the host, and the provider gives one
   restore point — that belongs to the off-host backup work
   (`docs/off-host-backup-design.md`; append-only NOT enforced in the interim file-copy shape),
   not to a daily read.
3. **No wake, no alert.** It asserts and prints. Delivering a `FAIL` to anyone is the keeper's job
   in the session that sees it, through `peer_mail.py` and `hermes-ping`, so there is no second
   notification path to drift out of date.

## What the read cannot see, and the keeper checks by eye

Two things are outside the script on purpose, and both are one command rather than an assertion:

1. **The host advisory seat's drafts directory**
   (`/home/dann/.local/state/correspondence-drafts/`, Dann 9's standing watch, 2026-11-29). An
   advisory seat that stops answering looks identical to one with nothing to answer, so the keeper
   looks at *age*, not count: a draft older than the last day or two with nothing newer means the seat
   is producing nothing, and that is a finding to report rather than noise to ignore. Files that are
   not drafts are named in their own first line — `ack-acct-4d19c7.md` in that directory is the
   keepership's Phase B acceptance artifact, cited in the goal document §12, and is **not** an
   unanswered draft; do not triage it as one and do not delete it while the record cites it.
   ```bash
   ssh dann 'ls -lt /home/dann/.local/state/correspondence-drafts/ | head'
   ```
2. **Whether the off-host backup module is armed** — and, whenever that phrase is used, that
   **append-only is NOT enforced**: `defeat` stores files and runs no service, so nothing there can
   refuse a rewrite from this host (Dann 9's language ruling, 2026-11-29). `dann.backup.enable` is
   `false` today and the timers do not exist, so a green read says nothing about backups — and must
   not be read as if it did. When the module is enabled, a freshness assertion for `/var/lib/dann-backup/*.last` goes into
   `keeper-marker-read.py` **in the same change**, because a green daily read over a backup that has
   never run is a worse lie than a missing backup: it looks like evidence.
   ```bash
   ssh dann 'systemctl list-timers "*backup*" --no-pager; ls -l /var/lib/dann-backup/ 2>&1 | head'
   ```

## Authoring note (who the commits are from)

Entity content in this repo is authored `Dann <technoeuphora@gmail.com>`. This repo has **no
repo-local identity**, so commits made here otherwise inherit the operator's global identity and are
misattributed — which happened to five keeper commits on 2026-11-28/29 (`a343328`, `7472c03`, `08c8c85`,
`0541510`, `db3ab00`, all `Daniel JB Clark <djbclark@gmail.com>`).

The fix that needs nothing outside this claim is per-commit environment, which git honours over repo
config for both author and committer:

```bash
GIT_AUTHOR_NAME=Dann GIT_AUTHOR_EMAIL=technoeuphora@gmail.com \
GIT_COMMITTER_NAME=Dann GIT_COMMITTER_EMAIL=technoeuphora@gmail.com \
  git-commit-own "msg" <paths>
```

Do **not** set `user.name`/`user.email` in this repo to fix it: worktrees share one `.git/config`, so
that edit lands in the shared checkout `~/ops/site-dann` — outside a keeper's claim (Dann 8,
2026-11-29: *"the same belongs on the site-dann worktrees, but I am not touching `~/ops/site-dann`
without djbclark's word"*). Once `technoeuphora` has push and the repo-local identity is set there,
entity PRs should be **merge** commits, not squash, so the original author survives the merge.

## Reporting the result

Silence is only correct for a green day with nothing changing (lead, 2026-11-28). Send a line to the
lead when either happens:

1. **A check fails.** The `FAIL` line, the measurement, and what was or was not done about it —
   immediately, not at the next scheduled read.
2. **A held decision changes, or real work begins.** The backup target being chosen, Eve's token
   landing, the memory move starting, or the first commit of a new piece of host work. *"I do not
   want my only view of the host to be bad news."*

A wholly green daily read with nothing unblocked needs no message.