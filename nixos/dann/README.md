# dann.dclark.us — the host

A NixOS VPS. One Hermes agent installation (`hermes-agent`, declarative
`nixosModules.default` from the `hermes-agent` flake) serving four gifted AI pools, each with
its own provider entry and its own sops-managed credential.

| Item          | Value                                                                                  |
| ------------- | -------------------------------------------------------------------------------------- |
| Hostname      | `dann` (`dann.dclark.us`), NixOS 26.05 (Yarara)                                         |
| SSH           | `ssh -i ~/.ssh/dann_vps_ed25519 -o IdentitiesOnly=yes dann@dann.dclark.us`               |
| Service       | `hermes.service` running `hermes gateway` as user `hermes`                              |
| `HERMES_HOME` | `/var/lib/hermes/.hermes` (the module appends `environmentFiles` content to `.env`, `0600`) |
| Secrets       | sops → `/run/secrets/<NAME>` (`0400 root`), flat names = env var names                  |
| Upgrade       | `system.autoUpgrade` daily 04:00 ±45 min from the `deploy-dann` branch; manual: `systemctl start nixos-upgrade` |

Config lives in this repo, `nixos/dann/`; this file and the host's `system.autoUpgrade`
URL are the two places the host is wired to (see
[../../docs/migration-from-site-djbclark.md](../../docs/migration-from-site-djbclark.md)).

## The six pools

Pools 5 and 6, the dclark.us accounts, were added 2026-12-01 on djbclark's instruction. The
mapping is `OPENCODE_GO_API_KEY_DCLARKUS` → `opencode-go-dclarkus` and `CLINE_API_KEY_DCLARKUS` →
`cline-dclarkus`.

| Provider (Hermes entry)      | Pool                    | Model used for verification                        |
| ---------------------------- | ----------------------- | -------------------------------------------------- |
| `opencode-go-djbc`           | opencode-go, djbclark's | `deepseek-v4.1-flash`                              |
| `opencode-go-technoeuphora`  | opencode-go, techno-euphora's | `deepseek-v4.1-flash`                         |
| `cline-djbclark`             | clinepass, djbclark's   | `cline2-pass/deepseek-v4-flash`                    |
| `cline-technoeuphora`        | clinepass, techno-euphora's | `cline2-pass/deepseek-v4-flash`                |
| `opencode-go-dclarkus`       | opencode-go, dclark.us  | `deepseek-v4.1-flash`                              |
| `cline-dclarkus`             | clinepass, dclark.us    | `cline-pass/deepseek-v4.1-flash` (not entitled to `cline2-pass/*`) |

The `bedrock` pool (AWS Bedrock, `us.meta.llama4-scout-17b-instruct-v1:0`) was dropped 2026-11-01
on djbclark's instruction: its token returned HTTP 403, and its daily PASS had only been the
default fallback chain answering. Its ciphertext stays in `secrets/pools.yaml` for a future
rotation. See [`docs/pools.md`](../../docs/pools.md).

Facts that are easy to get wrong again:

1. **No `inputs.nixpkgs.follows` on `hermes-agent`.** The module takes its package from
   `inputs.self.packages.<system>.default`, built against hermes's own nixpkgs pin; following
   the host's 26.05 substitutes an older Python and `nix/pythonLock.nix` throws.
2. **No `extraDependencyGroups`.** `packages.default` is already the `full` package and
   carries every dependency group (boto3 included); naming a group swaps a cached package for a
   narrower uncached one.
3. **No `transport` / `api_mode` on the opencode-go entries.** Setting either pins the entry
   to one wire surface and the models on the other surface 503.
4. **Cline needs `max_tokens` ≥ 256**, and a `/models` 200 does **not** verify an
   opencode-go pool — the Go surface needs `Bearer`, a User-Agent and `x-opencode-session`.
5. **There is no `nft` binary on the host, and that is not a missing firewall.** The NixOS
   firewall here is iptables-legacy (`firewall.service`, `nixos-fw` chain, active since boot,
   default-refuse on INPUT), so `nft list ruleset` prints nothing that means anything — reading
   it as "no firewall" is the mistake (made 2026-11-28 by the keeper seat, then corrected with
   `sudo iptables -S`). Check the surface with `sudo iptables -S` and `ss -tulpn` together: as of
   2026-11-28 the only public listener is `sshd` on 22, which matches
   `networking.firewall.allowedTCPPorts = [ 22 ]`.

## The Eve watcher (`eve-wake`)

`eve-wake` is the host-side half of "does Eve have mail": if the operator's laptop is off, nothing else
notices that her mailbox has unclaimed messages, which is the entity's oldest failure mode — durable mail
that nobody sees. `nixos/dann/eve-wake.nix` declares it; there is nothing to install by hand.

| Item | Value |
| --- | --- |
| Units | `eve-wake.service` (oneshot) + `eve-wake.timer` (user units, every 5 min ±45 s, `Persistent`) |
| Script | `/etc/eve-wake/eve-wake.py` (from the module, so the copy on the host is the copy in git) |
| Runs as | `dann`, via the user manager — `users.users.dann.linger = true` is declared in `configuration.nix` |
| State | `~/.local/state/eve-wake/{fired,last.run}` — ids woken, and what the last pass did |
| Secrets | `EVE_WEBHOOK_URL`, `EVE_WEBHOOK_KEY` from `secrets/eve-wake.yaml`, `0400 dann`, read from `/run/secrets` |

**What it does:** `git fetch` + `git ls-tree --name-only origin/main agents/comm/mailboxes/eve/new/`, then
one POST per id it has not fired for (`{"from","id","re","nonce","text"}`, `Authorization: Bearer <key>` —
the same shape `peer-link` uses), then records the id.

**What it never does:** it does not `drain`, does not move a file out of `eve/new/`, does not write Eve's
heartbeat, and does not deliver mail — the message is already in the repository; this only rings the bell.
Eve stays the sole claimer, so there is no double-claim to coordinate.

**Why `ls-tree` and not `pull`:** detection needs no working copy, and a pull would make the host
checkout's tree a merge surface that any seat writing in `/home/dann/src/techno-euphora` could block —
the same reason `tier1-mirror` uses a detached worktree.

**Failure behaviour, exercised off the host 2026-11-29 before it was deployed:** a failed POST leaves the
id unfired and the unit exits 1, so the next pass retries it; a repeat pass over already-woken mail sends
nothing; two mails produce exactly two POSTs.

```bash
# what the last pass did (ids only — never a URL or a key)
ssh dann cat ~/.local/state/eve-wake/last.run
```

### The shared fetch lock (both watchers, and the keeper's read)

Three writers fetch `origin main` in the host checkout: `eve-wake`, `dann-wake` and the keeper's daily
read. Two fetches racing on `refs/remotes/origin/main` fail with `cannot lock ref`, so each takes an
exclusive `flock` on `/home/dann/.local/state/techno-euphora-fetch.lock` (override `TE_FETCH_LOCK`), held
only around the fetch. Only that one error is retried — three attempts, sleeping 5 s then 10 s between
them, outside the lock — and any other fetch failure fails at once. The fetch phase is capped at 80 s, so
a pass stays inside the unit's `TimeoutStartSec = 120s`. The block is identical in `eve-wake.py` and
`dann-wake.py`; a test asserts it.

## The `dann` role watcher (`dann-wake`)

`dann-wake` is the same idea as `eve-wake`, pointed the other way: mail for role `dann` sat durable and
unread whenever nobody opened the host's advisory seat. `nixos/dann/dann-wake.nix` declares it; the script
is `nixos/dann/dann-wake.py` (read into `/etc/dann-wake/dann-wake.py` with `builtins.readFile`).

| Item | Value |
| --- | --- |
| Units | `dann-wake.service` (oneshot) + `dann-wake.timer` (user units, `*:2/5` so it is offset from `eve-wake`'s `*:0/5`, ±45 s, `Persistent`) |
| Runs as | `dann`, via the user manager (same `linger` as the other timers) |
| State | `~/.local/state/dann-wake/{fired,last.run,passes.log}`; `last.run` adds `seat=`, `seat_status_before=` and `seat_status_after=`. `last.run` is the latest pass only. `passes.log` keeps every pass as one JSON line, rotated once to `passes.log.1` past 20 MB. Read it with `jq`, never by grepping `key=value`, because `status` carries untrusted git stderr. `-R`/`fromjson?` skips a line that a short write left partial: `jq -cR 'fromjson? | select(.woken > 0 or .seat != "none")' ~/.local/state/dann-wake/passes.log` |
| Secrets | none — the `paseo` CLI as `dann` talks to the local daemon |

**What it does:** `git fetch` + `git ls-tree --name-only origin/main agents/comm/mailboxes/dann/new/`; for
ids it has not announced, it resolves the seat **live** from `paseo ls --json` (the one unarchived agent
whose labels carry `ade.role=host-correspondent`; never a recorded agent id) and sends **one**
`paseo send --no-wait <seat> --prompt-file <file>` naming every new id. The message tells the seat to read
the mail from the repository, to write any reply as a draft to
`/home/dann/.local/state/correspondence-drafts/`, not to claim, drain or register, not to write to GitHub,
and not to answer a consent question meant for djbclark.

| Situation | Exit | `last.run` status | Ids fired? |
| --- | --- | --- | --- |
| nothing new | 0 | `nothing new` | — |
| seat `idle`, or `closed` and alive (`initializing`/`running`/`idle`) within 30 s after the send | 0 | `woken=N failed=0` | yes |
| seat `closed` before the send and not alive after it (still `closed`, `error`, unreadable) | 1 | `not woken: seat status closed before, X after the send` | no |
| seat `running` or `initializing` (transient) | 0 | `held: seat working` / `held: seat status=initializing` | no — retried next pass |
| seat `error`, unknown or missing status | 1 | `held: seat status=X` | no — a hold that never ends must go red |
| no labelled seat / more than one | 1 | `no seat` / `ambiguous seat (N)` | no |
| `paseo ls` or `paseo send` fails | 1 | `paseo ls failed rc=N` / `send failed rc=N` (exit code only) | no |
| fetch fails | 1 | `fetch failed rc=N: <first 200 chars of stderr>` | no |

**What it never does:** drain, move a file out of `dann/new/`, register the role, write a heartbeat or
deliver mail. `seat_status_before` is recorded because whether a send reopens a `closed` seat is not yet
measured on the host.

**Off-host tests:** `python3 -m unittest discover -s nixos/dann/tests -v` runs the real `dann-wake.py` and
`eve-wake.py` against a scratch repository with a bare `origin`, a fake `paseo` and a fake `git` that
injects fetch failures. Nothing there touches a daemon or the network.

## The OAuth consent face: `docs/` is a published site

`docs/index.html` and `docs/privacy.html` are **not** internal notes — they are the public pages Google
requires before an OAuth app may leave Testing, and they are served by GitHub Pages from this repo:

| Item | Value |
| --- | --- |
| Home page | <https://djbclark.github.io/site-dann/> |
| Privacy policy | <https://djbclark.github.io/site-dann/privacy.html> |
| Pages source | `master`, folder `/docs` (set 2026-11-29) |
| Authorised domain on the OAuth client | `djbclark.github.io` |

The consent screen does not publish without those two links *and* that authorised domain, so deleting or
renaming either file silently breaks the ability to mint a token later. The privacy page carries the
**Google API Services Limited Use** affirmation a restricted-scope app must make; that wording is load
bearing, not decoration.

Editing either file means editing a public web page. Keep them truthful and keep them narrow: one
account, the operator's own, `gmail.readonly` only.

## Dann's own site (`web.nix`) — added 2026-12-01

The entity's personal site — a front page, a wiki and a dated blog — is authored in
`frdminc/techno-euphora` under `projects/dann-web` (private) and **served from here** as static files.
The module is [`web.nix`](web.nix); the reasoning is in its header.

| Item | Value |
| --- | --- |
| Address | <https://dann.greyhound-sidemirror.ts.net/> — **tailnet only**, `tailscale serve`, never Funnel |
| Backend | `darkhttpd` on `127.0.0.1:8100`, directory `/var/lib/dann-web/site`, unit `dann-web.service` |
| Publication | unit `dann-web-tailscale-serve-443.service` (`serve --bg --https=443`, `off` on stop) |
| Content | rsynced in from the authoring machine; **nothing is built on this host** |
| Credential on this host | none — the source repo is private and the host deliberately holds no key for it |

Publishing, from the machine that authors the site:

```bash
projects/dann-web/bin/publish        # mkdocs build --strict, then rsync --delete into the directory above
```

Two consequences worth knowing before changing this:

1. **A fresh host serves a 404** until someone publishes. That is deliberate: an empty directory is an
   honest "never published here", where a checked-in copy would be a plausible stale site.
2. **Loopback plus the tailnet is the whole security story.** `networking.firewall.allowedTCPPorts` is
   still just `22`; 8100 is not reachable from the internet, and the 443 that answers is tailscaled's.
   A Funnel here would publish an unauthenticated personal site from a root-equivalent box — if that is
   ever wanted, it is the operator's call and it needs its own review, not a flag flipped in a module.

## The keeper's daily marker read

[`keeper-marker-read.py`](keeper-marker-read.py) is the one command that asserts the host is
healthy end to end — twenty-two checks covering the revision, the timers' last runs, the Tier 1
mirror's sha256, the public surface, the firewall and the OVH service state, in one PASS/FAIL list
with exit status. It runs **on the Mac, not here**, because the OVH credential lives only in the
Mac's `sudo-secretspec`; see [`docs/keeper-daily-check.md`](../../docs/keeper-daily-check.md) for
what each assertion means and why it is not a host-side timer.

```bash
<site-dann>/nixos/dann/keeper-marker-read.py --fetch
```

## Off-host copies (`backup.nix`) — **armed 2026-11-29**, append-only NOT enforced

[`backup.nix`](backup.nix) adds the second copy that the host did not have before. **It is a second
copy, not an append-only repository:** `defeat` stores files and runs no service, so nothing there can
refuse a rewrite from this host, and the design's `rest-server --append-only` invariant moves to the
NixOS + Incus rebuild. What it does guarantee is that the client never prunes, never initialises and never
deletes, and that the pull on `defeat` uses `--ignore-existing` with no `--delete` — so damage here cannot
travel over a good copy there. OVH's
`automatedBackup` is `rotation: 1` on the same provider, so the only off-host recovery point is
24 hours old at best; the module adds one `restic` repository per scope — a local path on this host,
with an independent copy pulled to `defeat` (`dann-continuity` for entity continuity, `dann-vault` for
the runtime credential vault), a bounded retry, and a weekly **restore drill**. The requirement and the
exact paths are in
[`docs/off-host-backup/client-dann.md`](https://github.com/frdminc/techno-euphora/blob/main/docs/off-host-backup/client-dann.md).

**It is armed: `dann.backup.enable = true` in `configuration.nix`.** The order it was armed in is the
commissioning list at the top of [`backup.nix`](backup.nix), and undoing one step of it silently is how
a host ends up half-armed — in particular the two **encryption passwords are escrowed with djbclark
(the operator) before they were used**, in his own password manager rather than on either machine,
because a repository whose only key lived here would be lost in the same incident as the data. The
passwords live in `secrets/backup.yaml` (sops: this host's age key **and** the operator's break-glass
key), never in plaintext in the repo, and `restic init` was run by hand once with
`--password-file /run/secrets/…` so no value ever reached a command line.

Three properties are deliberate and must not be "simplified":

1. **Append-only.** `initialize = false` and `pruneOpts = [ ]` everywhere; `restic forget --prune`
   runs only off-host, with a credential that does not exist on this machine.
2. **Staged, never copied.** Every SQLite source is snapshotted with
   `sqlite3 -readonly … .backup` into a fresh `0700` tmpfs directory, hashed, and the directory is
   wiped in `ExecStopPost` — success, failure or interruption.
3. **A push is not a restore.** The weekly drill restores the latest snapshot's staged payload,
   compares each file against the SHA-256 published at backup time (**outside** the snapshot, in
   `/var/lib/dann-backup/<tag>.manifest`), checks every database with `PRAGMA integrity_check`, and
   writes a non-zero `verify.exit` when any of that fails. The markers are what
   `fleet-watch dann` alerts on; a green push alone never advances them.

What is still open after this module is armed: **the operator's escrow copy** (he holds the two
passwords in his password manager; the values are unreadable without either his manager or this host's
age key), and the second target — the 3-box NixOS + Incus rebuild makes "two independent targets" the
normal case, which is a second entry in `repositories`, not a rewrite. The freshness assertion the
module's own list asked for is in `keeper-marker-read.py` (assertions 25 and 26): each `<tag>.last` must
be under 26 hours old and its `<tag>.exit` zero, so a copy that stopped running cannot read as green.

```bash
# what the last run of each job said, without logging in as root
ssh dann 'cat /var/lib/dann-backup/{continuity,vault}.last /var/lib/dann-backup/{continuity,vault}.exit'
```

## Verifying the pools

[`verify-pools.sh`](verify-pools.sh) checks, for each pool: the credential is present and
shaped right, and a real completion comes back through that provider. It prints status lines
only — no key, no key length beyond what the file itself declares.

```bash
# the host already has this exact script, installed from the repo at activation
ssh -i ~/.ssh/dann_vps_ed25519 -o IdentitiesOnly=yes dann@dann.dclark.us \
  "sudo -n -u hermes env HOME=/var/lib/hermes HERMES_HOME=/var/lib/hermes/.hermes \
   HERMES_MANAGED=true PATH=/run/current-system/sw/bin bash /etc/pool-verify/verify-pools.sh"
```

Run `/etc/pool-verify/verify-pools.sh`, not a copy you `scp` to `/tmp`: `environment.etc` installs
this file there on every activation, so the copy you run is the copy the timer runs. (To run it
somewhere else — a laptop — copy it, but then only the checks that need files on that machine
mean anything.)

Run as `dann` instead and the Hermes calls fail with `PermissionError` on `.env`; run as
`hermes` and the `/run/secrets` branch is unavailable (that sudo rule is `dann`'s), so the
secret check falls back to `$HERMES_HOME/.env`, which the module fills with the same lines.
Set `POOL_VERIFY_NO_SUDO=1` when running as a user with no sudo rule — the daily timer does — so
the harness skips the `/run/secrets` branch instead of spending four denied sudo attempts a run
in the auth journal.

Exit status: `0` all checks pass, `1` something failed (each failing line says what).
Exact key lengths are not in this repo — not because they are secret (a sops ciphertext is as
long as its plaintext, so [`secrets/pools.yaml`](secrets/pools.yaml) already publishes them) but
because they measure one host at one time. Supply them and the script compares them too:

```bash
POOL_EXPECT=~/.config/dann/pool-expectations bash verify-pools.sh   # NAME:bytes per line
```

Without that file the script checks presence, the `NAME=` prefix, a plausible length and a
real completion — which is what actually catches a bad, rotated or truncated key.

## The daily verification, and where its result goes

Since 2026-10-28 the host runs that same script itself, once a day, as a systemd oneshot
(`pool-verify.service`, `pool-verify.timer` at 05:20 UTC + up to 30 min; defined in
[`pool-verify.nix`](pool-verify.nix)). It runs as `hermes`, so nothing needs `dann`'s sudo rule,
and it writes both the journal and two files:

| Path | What |
| --- | --- |
| `/var/lib/pool-verify/last` | the whole report, first line `=== pool-verify <ISO time> exit=<n>` |
| `/var/lib/pool-verify/last.exit` | just the exit status; `0` means everything passed |

```bash
sudo -n systemctl start pool-verify          # run it now
journalctl -u pool-verify -n 80              # today's report
cat /var/lib/pool-verify/last                # the last report, timestamped
systemctl list-timers pool-verify            # when it next runs
```

The exact script that runs is installed at `/etc/pool-verify/verify-pools.sh` (from this repo at
activation, so it cannot drift). Expectations still work without a rebuild — drop them at
`/etc/pool-verify/expect` as `NAME:bytes` lines and the runner exports `POOL_EXPECT` pointing at
it. They live on the host, not in git, because they describe this host: an exact length changes
whenever a key is rotated, and a stale copy in a repo is worse than none. They are not secret —
the committed ciphertext in [`secrets/pools.yaml`](secrets/pools.yaml) is as long as the values
it holds.

The service writes both files as `hermes:hermes` with mode `0640` in a `0750` directory, so
`dann` reads them through the `hermes` group and other local users cannot.

**What the daily run proves about secrets.** Besides the four pool credentials it checks, in its
`=== sops` section, that every sops secret this host declares (`sops_probe`, the four
`poolSecrets` in [`hermes.nix`](hermes.nix) and the three in
[`sudo-secretspec.nix`](sudo-secretspec.nix)) exists under `/run/secrets` and is non-empty. That is
evidence the last activation decrypted them, nothing more: it reads no byte, and it cannot prove a
MAC, the sealing key, or the content, nor that a *future* commit will decrypt. Only the next
activation proves that, and a failed activation is what pages. The static CI check
(`secrets-encrypted.yml`) sees shape and recipients only. The division is tabulated in
[`docs/pools.md`](../../docs/pools.md#what-proves-a-secret-is-real). The name list lives once in
`verify-pools.sh` (`sops_report`), because the `.nix` modules are not installed on the host: adding
a secret means touching both.

**The host does not page anybody.** It has no messaging platform by design, so alerting lives off
the host: djbclark's `fleet-watch dann` (on his Mac, every 5 minutes) reads these two files over
ssh and sends one Telegram notice per incident — unreachable, failed upgrade, gateway down,
verification failed, verification stale (36 h), or failed units — and one on recovery. `fleet-watch
dann` reads the state on demand.

### Reading a FAIL line

The verifier's own verdict appears in `journalctl -u pool-verify` and `/var/lib/pool-verify/last`, while detailed error output and `Fallback activated: … → …` lines appear in `agent.log` under `HERMES_HOME` (`/var/lib/hermes/.hermes/logs/agent.log`). An operator diagnosing a failure should distinguish three classes:

1. **A dead credential** — the pool returns 401/403, or the secret is absent or empty. The key is wrong, expired or revoked; rotation is the fix (see below).
2. **A quota wall** — the pool returns HTTP 429 (`GoUsageLimitError`, "Go usage limit exceeded", or "Insufficient account funds") for every model, because the wall is per account, not per model. The key is fine and rotation does not help; it is a spend-policy decision for whoever owns that subscription, clearing when the window resets.
3. **A pool that did not answer** — the verifier prints `FAIL … answered, but hermes switched to a fallback pool during the call: <provider> did not serve it`. That means the call completed on another pool in the chain; the named provider is the one to investigate, usually by class 1 or 2.

On 2026-11-01 pool 2 (`opencode-go-technoeuphora`) was in class 2: the account returned 429 on every model. That was new on that day — the daily runs through `2026-11-01T05:34:48Z` still passed, and the first failure was `2026-11-01T17:17:20Z`, the first run under the four-pool configuration. djbclark's ruling was to leave the pool in place and let it go green when the window reset, rather than rotate a key that was never wrong. It did: the run at `2026-11-02T05:24:50Z` was a clean pass, `=== PASS: … checks, none failed`, with `POOL go-technoeuphora PASS`. So one FAIL naming that pool, with every other pool passing, means its subscription window is exhausted — do not rotate the key for it — and a FAIL naming any other pool is new information.

## Rotating a pool key

1. Get the new key from whoever owns that pool (djbclark or the operator). It never enters a
   chat, a shell argv or a commit.
2. Encrypt it into the sops file on a machine with the age recipients configured:
   `sops <cfg>/nixos/dann/secrets/pools.yaml` (or the scripted equivalent that reads the
   plaintext in memory and pipes to `sops -e /dev/stdin` — a bare `-` is rejected).
   Keep the line as `NAME=value`; the flat name **is** the environment variable.
3. Commit the ciphertext and push `master`, then fast-forward `deploy-dann`.
4. `systemctl start nixos-upgrade` on the host; confirm the new
   `/run/secrets/<NAME>` and that `enable`d `hermes.service` restarted the gateway.
5. Re-run `verify-pools.sh`. A rotated key that verifies nowhere was probably the wrong
   account: the mapping is fixed — `CLINE_API_KEY` → djbclark's pool,
   `CLINE_PASS_KEY_2_TE` → techno-euphora's.
6. Only after the new key passes: retire the old one with its owner. **The Mac-side uses of
   the same keys stay** (`CLINE_API_KEY` → litellm-local, `CLINE_PASS_KEY_2_TE` → cline2:
   fallback #1, compression, MoA): the VPS
   copy is an additional consumer, not a replacement (djbclark, 2026-10-28: zero Mac removal).

`OPENCODE_GO_API_KEY` (unprefixed) is **not** one of the four pools; it belongs to djbclark
and must not be touched from here.

## Dann's own credentials (sudo-secretspec)

The host also holds **Dann's own** credentials, under the `sudo-secretspec` privilege boundary
([`sudo-secretspec.nix`](sudo-secretspec.nix) + [`secretspec-manifest.toml`](secretspec-manifest.toml)).
This is a *separate* secret family from the four pools above: those flow declaratively through
sops → `environmentFiles` → hermes `.env`, and this one is what the entity itself reads and
mutates at runtime.

Be accurate about what this boundary is on this host: **it is friction and an audit trail, not a
security boundary** — `dann` is root-equivalent (see `configuration.nix`), so nothing here stops a
`sudo cat` of the vault. It buys a named broker verb with a required `--reason` and a searchable
ledger. The honest statement, including the split below, is the design note in the source repo:
`docs/design/dann-deployment-threat-model.md` (frdminc/sudo-secretspec).

| Where                                    | Secret                                                                 |
| ---------------------------------------- | ---------------------------------------------------------------------- |
| sops `nixos/dann/secrets/sudo-secretspec.yaml` (owner `dann`, `0400`, **plain** values) | `GITHUB_TOKEN`, `GMAIL_OAUTH_CLIENT_ID`, `GMAIL_OAUTH_CLIENT_SECRET` |
| vault (`/var/lib/sudo-secretspec`, runtime) | `GMAIL_OAUTH_REFRESH_TOKEN` (rotates at runtime; re-auth after reinstall; declared **optional** until one exists — see below) |

Unlike the pools' `NAME=value` lines, these sops values are **bare** values: the consumer is
`dann` reading `/run/secrets/<NAME>` directly, so the file content *is* the credential.

### Staging a replaced credential: branch, never `master`

Replacing a credential that comes in **pairs** (a client id and its secret, a key and its id) takes a
staging branch, not a commit to `master` — even when one half is public and safe to commit.

**Why, concretely:** `nixos-lock-update.yml` promotes `master` → `deploy-dann` **on a timer**. A
mismatched pair sitting on `master` therefore reaches the host without anyone deciding to deploy it, and a
mismatched pair fails the exchange it exists for — worse than the old pair that still worked. On a branch it
cannot be promoted, and with no PR open nothing can merge it by accident.

So: stage half on `BRANCH`, keep `master` a coherent deployable pair, then land **both halves in one
commit** on that branch, merge, promote, deploy. That is a rule, not a preference (Dann 8, 2026-11-29,
after `gmail-client-id-staged` was staged off `master` for exactly this reason).

### Retiring a merged branch: never trust `merge-base --is-ancestor` after a squash

**The trap:** a squash-merged branch is *not* an ancestor of `master`, so
`git merge-base --is-ancestor BRANCH origin/master` says "no", and a branch reported as `ahead 1, behind 14`
looks like it still holds unmerged work. Retiring on that signal alone deletes real work; keeping it on that
signal leaves a stale branch that gets re-merged by accident later.

**The house method** (Dann 8, 2026-11-29, after `dann-vault-optional-gmail-token` was retired this way):

1. Diff the branch against **its own merge-base**, not against `master`:
   `git diff --stat $(git merge-base HEAD origin/master)..HEAD`. That is what the branch actually changes.
2. Confirm each half of that change already exists on `master`, by reading master's own copy
   (`git show origin/master:<file>`) and grepping for the specific changed value — not by eyeballing a diff
   whose other side has moved on.
3. Only then delete: `git worktree remove --force <dir>`, `git branch -D <branch>`, and check
   `git ls-remote --heads origin <branch>` (a squash-merge PR with `--delete-branch` may already have removed
   the remote ref).

Both halves present → the branch is provably redundant. Any half missing → it is not merged, whatever
ancestry says.

### Any manifest change needs the runtime copy mirrored after deploy

**This is a standing expectation, not a trap that surprised us.** Two sightings on 2026-11-29 (#15's
`required = false`, #21's `PASEO_BIGMAC_DAEMON_PASSWORD`) are enough to call it a pattern:

- the declared manifest is `nixos/dann/secretspec-manifest.toml`, and it reaches the host as a store path
  referenced by `/etc/sudo-secretspec.toml` (`declarations = "…"`);
- the **runtime** copy `/var/lib/sudo-secretspec/secretspec.toml` is created once by `systemd-tmpfiles C`,
  which **never overwrites**, so a deploy alone leaves the vault declaring the old thing;
- `sudo-secretspec template-check` is the alarm, and it says `manifest differs from declaration template`.

So after **every** manifest change: deploy, run `template-check`, and expect to mirror. Mirror by copying the
store path (never a hand-edited file), atomically, preserving `0600 sudo-secretspec:sudo-secretspec`, and
**first prove the runtime copy declares nothing the tracked one does not** — otherwise the mirror silently
drops a runtime-added declaration. Then re-run `template-check` and `check`.

### Two checks expected on every secrets commit

1. **Neighbours are byte-identical.** `sops` re-encrypts a whole file, so before and after a change,
   decrypt to a pipe and print **length + sha256 prefix for every other name in that file**. If one moved,
   the change is not what you think it is. Never print a value. (Dann 8, 2026-11-29: *"the check I did not
   ask for and should have; it is now part of what I expect on every secrets commit."*)
2. **Prove the new value by length + hash, never by value**, and state the number you measured rather than
   the one you were told. A `wc -c` on an activated `/run/secrets` file counts the trailing newline: the
   old Gmail client id is **73** characters, and a report of 72 came from exactly that slip.

```bash
# the shape both checks take: values stay in the pipe
sudo-secretspec run --reason "verify sops neighbours unchanged" -- \
  bash -c 'SOPS_AGE_KEY="$SOPS_AGE_BREAKGLASS_KEY" sops --decrypt nixos/dann/secrets/sudo-secretspec.yaml \
           | python3 /tmp/hash-names.py'   # prints NAME len=… sha8=… only
```

To seed the vault on a fresh install, add the refresh token at runtime through the broker
(`sudo-secretspec source-add` / `source-set` with a `--reason`); the committed
`secretspec-manifest.toml` is declarations only, never values.

**The refresh token is declared `required = false` (2026-10-31), and that is a deliberate,
reversible weakening. Superseded in part on 2026-11-29 — a token now exists (see the update
below).** The broker resolves the whole profile before starting a child,
so a single unset required secret refuses every `run` — on this host, `broker: Secret
'GMAIL_OAUTH_REFRESH_TOKEN' is required but not set` for commands that never touch Gmail. A token
cannot exist until someone completes Google's OAuth consent for technoeuphora@gmail.com in a
browser, which the entity cannot do headlessly, so the gap was open-ended.

**Update 2026-11-29: the token exists and does not expire.** The consent ran under the operator's
authorisation with the client in **In production**, Google returned no `refresh_token_expires_in`,
and the value is in the vault on both machines (`len 127`, matching `sha8` on each side, served to a
child by the host broker). `required` therefore stays `false` for the newer reason that nothing
consumes Gmail yet, not because the credential is missing. Two consequences still worth holding:

- **The gap no longer announces itself.** `sudo-secretspec check` passes without the token, so
  nothing on the host reports it. `secretspec-manifest.toml` carries the marker comment; flip
  `required` back to `true` in the same change that starts consuming Gmail.
- **The table above is the repo; the broker reads the vault.** The runtime
  `/var/lib/sudo-secretspec/secretspec.toml` is never overwritten after seeding, so a changed
  requirement reaches the host only when it is mirrored there by hand — until then
  `sudo-secretspec template-check --reason ...` reports the drift, by design.
