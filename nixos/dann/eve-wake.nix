# eve-wake — detect mail for role `eve` and wake her webhook, from the host.
#
# Why this lives on `dann` and not on the Mac: if the operator's laptop is off, nothing on the Mac
# notices that Eve has mail, so the entity's oldest failure mode returns — a mailbox that is durable and
# invisible. This timer is the host-side watcher for that direction only.
#
# What it deliberately does NOT do (any of these would be a second claimer and a lost message):
#   * it never runs `peer_mail.py drain` and never moves a file out of `eve/new/`;
#   * it never writes Eve's heartbeat;
#   * it never delivers mail — the message is already in the repository. It only rings her doorbell.
#
# Detection is `git fetch` + `git ls-tree origin/main …/eve/new/`: no `git pull`, so the host checkout's
# working tree is never a merge surface and a seat writing in it cannot block the watcher (the same
# reason `tier1-mirror` uses a detached worktree). Read-only against the remote.
#
# Secrets: `EVE_WEBHOOK_URL` and `EVE_WEBHOOK_KEY` come from `./secrets/eve-wake.yaml`, rendered by
# sops-nix to /run/secrets, owner `dann` 0400 — the timer runs as `dann` and reads them, nothing prints
# either value (the log records mail ids, never a URL).
{ config, lib, pkgs, ... }:

let
  stateDir = "/home/dann/.local/state/eve-wake";
in
{
  # ── the two names, declared by djbclark's ruling 2026-11-28 ────────────────────────────────
  sops.secrets = lib.genAttrs [
    "EVE_WEBHOOK_URL"
    "EVE_WEBHOOK_KEY"
  ] (_: {
    sopsFile = ./secrets/eve-wake.yaml;
    owner = "dann";
    group = "users";
    mode = "0400";
  });

  # ── the watcher ───────────────────────────────────────────────────────────────────────────
  environment.etc."eve-wake/eve-wake.py".text = builtins.readFile ./eve-wake.py;

  # Runs as `dann`; `git` and `python3` are the only things it needs on PATH.
  systemd.user.services.eve-wake = {
    description = "Wake Eve's webhook when new mail sits in her mailbox";
    path = [ pkgs.git pkgs.python3 ];
    # Global user units start in every user manager, root's included (a long root ssh session starts
    # user@0). Run only as `dann`: as root the pass would create root-owned files under /home/dann.
    unitConfig.ConditionUser = "dann";
    environment = {
      # Python's TLS needs to know where the CA bundle is in a unit that has no login environment.
      SSL_CERT_FILE = config.security.pki.caBundle;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 /etc/eve-wake/eve-wake.py";
      # djbclark-approved 2026-11-28: a local timer plus a webhook POST. Nothing else.
      NoNewPrivileges = true;
      PrivateTmp = true;
      # No ProtectSystem/ProtectHome here on purpose: the detection pass runs `git fetch` in the host
      # checkout, so it needs write access to /home/dann/src/techno-euphora/.git. Sandboxing that away
      # would make the unit fail for a reason that reads like a network error.
      TimeoutStartSec = "120s";
    };
  };

  systemd.user.timers.eve-wake = {
    description = "Every five minutes: does Eve have unclaimed mail?";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      RandomizedDelaySec = "45s";
      Persistent = true;
      Unit = "eve-wake.service";
    };
  };
}
