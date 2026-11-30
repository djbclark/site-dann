# dann-wake — tell the host-correspondent seat that mail for role `dann` is waiting, from the host.
#
# The sibling of `eve-wake.nix`, and the same shape on purpose: a systemd *user* timer that runs as
# `dann`, does `git fetch` + `git ls-tree origin/main agents/comm/mailboxes/dann/new/`, and compares
# the ids with the ones it has already announced. Where eve-wake rings a webhook, this one sends ONE
# `paseo send --no-wait` to the seat that carries the label `ade.role=host-correspondent`, found live on
# every pass (an agent id is an instance, never recorded), and only when that seat is not mid-turn.
#
# Why it exists: the host's advisory seat had no wake (techno-euphora agents/state, HOST-THOUGHT-THREADS),
# so mail for `dann` sat durable and unread whenever nobody opened that tab.
#
# What it deliberately does NOT do (any of these would be a second claimer and a lost message):
#   * it never runs `peer_mail.py drain` and never moves a file out of `dann/new/`;
#   * it never registers the role and never writes a heartbeat;
#   * it never delivers mail — the message is already in the repository.
#
# No secrets: the paseo CLI, run as `dann` with no `--host`, talks to the local daemon.
#
# The script is a standalone file so the off-host tests (`tests/test_wake.py`) import the real thing.
{ config, lib, pkgs, ... }:

{
  environment.etc."dann-wake/dann-wake.py".text = builtins.readFile ./dann-wake.py;

  # Runs as `dann`. `git` and `python3` for the pass, the daemon's own Paseo package for the CLI; the
  # system profile is the fallback for a package layout that does not put `paseo` in its own bin/.
  systemd.user.services.dann-wake = {
    description = "Tell the host-correspondent seat when mail for role dann is waiting";
    path = [ pkgs.git pkgs.python3 config.services.paseo.package "/run/current-system/sw" ];
    # Global user units start in every user manager, root's included (a long root ssh session starts
    # user@0). Run only as `dann`: as root the pass would create root-owned files under /home/dann.
    unitConfig.ConditionUser = "dann";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 /etc/dann-wake/dann-wake.py";
      NoNewPrivileges = true;
      # No ProtectSystem/ProtectHome, no PrivateTmp: like eve-wake the fetch writes the host checkout's
      # .git, and the paseo CLI must reach the daemon exactly as an interactive `dann` shell does.
      # Worst case: the fetch phase (capped at 80 s), three CLI calls at 15 s each (resolve, re-resolve,
      # send), then the post-send check of a closed seat (POST_WAIT_S, plus one CLI call that may start
      # just before its deadline): 80 + 45 + 5 + 15 = 145 s. A pass killed after the send but before
      # `fired` is written would wake the seat twice, so the budget leaves room. The timer is every
      # 5 minutes and systemd never starts a oneshot that is still running, so passes cannot overlap.
      TimeoutStartSec = "240s";
    };
  };

  # Offset from eve-wake's `*:0/5` so the two watchers do not fetch in the same second.
  systemd.user.timers.dann-wake = {
    description = "Every five minutes: does the dann role have unclaimed mail?";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:2/5";
      RandomizedDelaySec = "45s";
      Persistent = true;
      Unit = "dann-wake.service";
    };
  };
}
