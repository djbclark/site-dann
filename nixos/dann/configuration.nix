{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

# The entity's own host: "dann" (dann.dclark.us), an OVH VPS-3 in Beauharnois (BHS), Canada.
# Installed 2026-10-25 with nixos-anywhere from vps-primary. This file is the *installed*
# configuration; the live config is the flake at github:djbclark/site-dann (this repo),
# promoted to its deploy-dann branch (docs/migration-from-site-djbclark.md). Never edit
# /etc/nixos on the host.
{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    # The entity's agent runtime and the four gifted AI pools (2026-10-27). Kept in its own file
    # because it is a whole subsystem: provider entries, model policy, and the sops secrets only
    # it consumes. It imports nothing and declares `services.hermes-agent` itself.
    ./hermes.nix
    # The daily proof that those pools and that gateway still work, and the on-disk result the
    # off-host pager reads (2026-10-28).
    ./pool-verify.nix
    # The entity's own credentials and the sudo-secretspec privilege boundary (2026-10-29). Kept
    # in its own file because it is a whole subsystem: the sops secrets only it consumes, the
    # `services.sudo-secretspec` enable, and the import-from-derivation the imported module needs.
    # It imports nothing and declares those itself. The module that defines the option is not
    # imported here: nixos/flake.nix supplies it (`sudo-secretspec.nixosModules.default`), and its
    # default `package` comes from that same flake. List order is irrelevant to option visibility,
    # since NixOS merges every module lazily.
    ./sudo-secretspec.nix
    # The host-side watcher for Eve's mailbox: declare + wake, never claim. Reads two sops secrets
    # and runs as a user timer, so it needs no root and no daemon.
    ./eve-wake.nix
    # Its sibling for the `dann` role: tells the host-correspondent seat (found live by label) that
    # mail is waiting, only when the seat is not mid-turn. No secrets; same user timer shape.
    ./dann-wake.nix
    # Paseo: the agent daemon, loopback-bound and published on the tailnet only. Phase A of
    # docs/entity-home/GOAL_thought-threads-on-the-host.md — no seat is defined here.
    ./paseo.nix
    # Dann's own site (frdminc/techno-euphora, projects/dann-web): a static server on loopback and a
    # tailnet publication on HTTPS 443. Content is rsynced in, never built here — the source repo is
    # private and this host holds no credential for it. See the header of web.nix.
    ./web.nix
    # Off-host encrypted copies (phased 3-2-1, Phase A): two restic repositories on this host's disk,
    # one per scope, an independent copy of each pulled to `defeat`, plus the weekly restore drill.
    # **APPEND-ONLY NOT ENFORCED** — `defeat` stores files and nothing there can refuse a rewrite;
    # read the header of backup.nix before changing anything here. Imported and ARMED
    # (`dann.backup.enable = true` below) 2026-11-29, after djbclark's ruling and with the
    # freshness assertion landing in the same commit — the commissioning list at the top of
    # backup.nix is the order it was armed in.
    ./backup.nix
  ];

  # ── Off-host copies ─────────────────────────────────────────────────────────────────
  # Armed 2026-11-29. The two passwords live in sops (`secrets/backup.yaml`), generated off this
  # host and escrowed with djbclark before they were used; `initialize = false` and
  # `pruneOpts = [ ]` are the invariant, and the repositories are created by hand, once, with
  # `restic init` — never by a unit. The keeper's daily read asserts each `<tag>.last` is fresh and
  # its `<tag>.exit` is 0, so "the copy has not run since yesterday" cannot look like "all fine".
  dann.backup.enable = true;

  # ── Filesystems ──────────────────────────────────────────────────────────────────────
  # DISKO OWNS THESE. It derives `fileSystems."/"` from the layout in nixos/dann/disko.nix
  # (`/dev/disk/by-partlabel/disk-main-root`) and defines it itself, so declaring it here
  # conflicts: "The option `fileSystems."/".device' has conflicting definition values".
  # Verified 2026-10-25 — this comment replaces a manual definition that failed evaluation.
  #
  # Swap too: disko's `type = "swap"` content adds the partition to `swapDevices` itself. A second,
  # manual `swapDevices` entry here (removed 2026-12-01) put the line
  # `/dev/disk/by-partlabel/disk-main-swap none swap defaults` into /etc/fstab TWICE, and
  # systemd-fstab-generator then logged "Failed to create unit file" at every activation (the
  # second .swap unit already existed). Measured on the host before the fix: two identical fstab
  # lines and one active swap (/dev/sda2, 8G). After it, fstab has one line and swap is unchanged.

  # ── Boot: BIOS, not UEFI ──────────────────────────────────────────────────────────────
  # Verified on the box 2026-10-25: /sys/firmware/efi is absent, so the firmware is BIOS even
  # though a /boot/efi partition existed on the *old* Debian install. A UEFI-style layout would
  # install an unbootable system. GRUB on the whole disk is correct here.
  boot.loader.grub = {
    enable = true;
    device = "/dev/sda";
    configurationLimit = 10;
  };

  # ── Network: STATIC, and the values are not guessable ────────────────────────────────
  # OVH gives a /32 address plus an explicit gateway. DHCP is not offered on this product, and
  # a wrong network config on a remote host means losing it — the only way back is the KVM
  # console (POST /vps/{serviceName}/getConsoleUrl). So these are written down literally.
  networking = {
    hostName = "dann";
    domain = "dclark.us";
    useDHCP = false;
    interfaces.ens3 = {
      useDHCP = false;
      ipv4.addresses = [ { address = "148.113.151.85"; prefixLength = 32; } ];
      ipv6.addresses = [ { address = "2607:5300:205:200::e8a2"; prefixLength = 128; } ];
    };
    defaultGateway = { address = "148.113.144.1"; interface = "ens3"; };
    defaultGateway6 = { address = "2607:5300:205:200::1"; interface = "ens3"; };
    nameservers = [ "9.9.9.9" "2620:fe::fe" ];
    # The interface address comes from the scripted backend (`networking.useNetworkd` is left at
    # its default, false): on the live host `network-addresses-ens3.service` is active and
    # systemd-networkd is inactive. That has nothing to do with the firewall line below.
    firewall.allowedTCPPorts = [ 22 ];
  };

  # ── Tailscale: the tailnet path to this host, so a wake leg does not need the Mac ────────────
  # Approved by djbclark 2026-11-28 (D1.9 Option 2): expose bigmac's Paseo daemon on Tailscale with an
  # ACL that admits dann.dclark.us. This half is only the prerequisite — joining the tailnet. Nothing
  # is advertised: no exit node, no subnet routes, and `--accept-routes`/`--accept-dns` stay off, so the
  # host's own resolvers (set above) are untouched and the tailnet cannot pull traffic through here.
  #
  # djbclark's ruling 2026-11-28: **ssh over the tailnet ON, direct WireGuard OFF.** `tailscale0` is a
  # trusted interface, so tailnet peers reach sshd on `dann` the same way they do on every other host —
  # and the public surface is unchanged, because the only `allowedTCPPorts` entry is still 22 and that
  # rule is not what admits a tailnet peer.
  #
  # Deliberately NOT added: `allowedUDPPorts = [ 41641 ]`. tailscaled binds that UDP port, but the
  # firewall drops it, so connections ride DERP relays. That is the intent, not an oversight: inbound
  # ssh over the tailnet and outbound DERP are two independent paths, and neither opens a public UDP
  # port. (Add the line only if a ruling wants direct WireGuard, and know it is new public exposure.)
  services.tailscale.enable = true;
  networking.firewall.trustedInterfaces = [ "tailscale0" ];

  # ...and tailscaled's OWN firewall chain has to go, or that UDP line above is decoration.
  #
  # Two corrections from 2026-11-29, both found by running it rather than reading about it:
  #
  # 1. tailscaled installs `ts-input`, jumps it FIRST in INPUT (`-A INPUT -j ts-input` ahead of
  #    `-A INPUT -j nixos-fw`) and that chain contains
  #    `-A ts-input -p udp -m udp --dport 41641 -j ACCEPT`. So with netfilter mode on, an unsolicited
  #    packet to 41641 from the internet WAS accepted, even though `allowedUDPPorts` is empty and
  #    `nixos-fw` has no such rule. The rule that mattered was in a chain this repo does not write.
  # 2. `--netfilter-mode` is a **`tailscale up`** flag, NOT a `tailscaled` one: putting it in
  #    `extraDaemonFlags` makes the daemon refuse to start ("flag provided but not defined"), which
  #    took the tailnet leg down until it was reverted. It lives in `extraUpFlags` (a pref stored in
  #    /var/lib/tailscale/tailscaled.state), so a rebuilt host must re-run
  #    `tailscale up --netfilter-mode=off` once after joining — the option alone cannot do it.
  #
  # Net effect with it off: `nixos-fw` is the only filter, so the tailnet reaches `sshd` through the
  # trusted interface above while unsolicited traffic to 41641 is refused. What is given up is
  # tailscale's own anti-spoof DROP for 100.64.0.0/10 on non-tailnet interfaces, on a host that
  # advertises no routes and forwards nothing. Note what does NOT change: direct peer-to-peer paths can
  # still form, because both ends initiate outbound UDP and conntrack admits the reply — `tailscale ping
  # bigmac` reports `via <ip>:41641`, not DERP. Closing inbound 41641 is not the same as forcing relays.
  services.tailscale.extraUpFlags = [ "--netfilter-mode=off" ];

  # MagicDNS ON, because without it `*.ts.net` resolves to the WRONG place and hangs instead of failing.
  # Measured on this host 2026-11-29 before the change, `getent ahosts
  # bigmac.greyhound-sidemirror.ts.net` returned Tailscale **Funnel**'s public addresses —
  # 2607:f740:f::b31 / 2607:f740:f::67 and, worse, 209.177.145.192 / 209.177.145.97 — and never
  # 100.113.53.87. Port 7263 is not open on any of those, so a client hangs looking legitimate rather
  # than failing fast. That is the hazard: it resolves, to the wrong place.
  #
  # `tailscale set --accept-dns=true` puts 100.100.100.100 in resolv.conf via openresolv (the manager this
  # host already uses), so `*.ts.net` resolves to tailnet addresses while the declarative upstreams
  # (9.9.9.9, 2620:fe::fe) stay as the resolvers for everything else — tailscaled forwards anything it is
  # not authoritative for. `extraSetFlags` is the option that exists; `extraSet` does not, and
  # `--accept-dns` is a `tailscale set`/`up` flag, never a `tailscaled` one (the 2026-11-29 outage).
  services.tailscale.extraSetFlags = [ "--accept-dns=true" ];

  # The MAC is recorded because a rebuilt host keeps it, and it is the stable identifier if the
  # interface name ever changes: fa:16:3e:85:99:96.

  # ── SSH: key-only, and both the keeper and the operator can get in ────────────────────
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
      MaxAuthTries = 3;
      LoginGraceTime = 30;
    };
  };

  # ── Users ────────────────────────────────────────────────────────────────────────────
  # `dann` is the entity's own account. It is root-equivalent, and that is deliberate
  # (djbclark, 2026-10-25: "give the entity root — simpler for automation, larger blast
  # radius accepted").
  #
  # BE ACCURATE ABOUT WHAT THIS IS. An earlier version of this comment claimed sudo "keeps
  # that boundary visible instead of hiding it behind uid 0". That was WRONG and is corrected
  # here, because a false claim of a boundary is worse than no boundary: someone will trust it.
  # The verified truth on this host (2026-10-25):
  #
  #     /etc/sudoers: %wheel ALL=(ALL:ALL) NOPASSWD:SETENV: ALL
  #     $ sudo -n id -u   ->  0
  #
  # So sudo is FRICTION, NOT A BOUNDARY. It costs one command prefix; it does not restrict
  # anything. The only real difference from uid 0 is that files dann creates without sudo are
  # owned by dann, and that a careless command has to be prefixed with `sudo` to be destructive.
  #
  # Why not make uid literally 0: it buys no security (the power is already there) and breaks
  # real things — /home/dann ownership, systemd --user units, NixOS's own user expectations.
  # "Root" here means root-equivalent, which is what this is.
  #
  # What actually mitigates the blast radius (and this is the honest list):
  #   1. The box is DISPOSABLE. Its whole configuration is in git
  #      (this repo's `nixos/dann/`, on `deploy-dann`), and a full reinstall measured ~2 minutes
  #      on 2026-10-25. There is nothing on it that cannot be rebuilt.
  #   2. It holds no data of its own yet — the entity's memory still lives on the Mac, which is
  #      exactly why phase 1 (memory) must add its own guards rather than relying on this one.
  #   3. Everything outward-facing, billable or irreversible still needs a fresh yes from the
  #      operator. That rule is about ACTIONS, and it survives root.
  users.users.dann = {
    isNormalUser = true;
    description = "Dann (the entity)";
    # All the user timers need the user manager to run with nobody logged in: `tier1-mirror` (installed by
    # hand 2026-11-26, which needed `loginctl enable-linger` on the live host), `eve-wake` and `dann-wake`. Declared
    # here 2026-11-29 so a rebuilt host gets it instead of rediscovering the failure as "the timer never
    # fires".
    linger = true;
    extraGroups = [ "wheel" ];
    shell = pkgs.bash;
    openssh.authorizedKeys.keys = [
      # The keeper's key (this instance). Installed on the box 2026-10-25.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFfX1Tx7KsxguMq3jCKJI/blGze2lHFxWJ5UrTnj7d3d dann-vps@dann.dclark.us"
      # The keeper's seat lives on vps-hub since the 2026-12 host move, and its duties are HOST READS
      # (/var/lib/dann-backup/*.verified after the drill, the OVH pushed-out date). The only keys there were the two
      # web-restricted ones — dann_web_checks has a forced `command` and dann_web_deploy is a tar channel — so nothing on
      # vps-hub could open a shell here and those reads were unpayable (measured 2026-12-13; see techno-euphora ledger row
      # KEEPER-DANN-SSH-ROUTE). This key is that route and nothing else: it is `dann`'s normal shell access, no more
      # privilege than the keeper key above, and it can be removed by deleting this line and redeploying.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKIbWfFpdwcd/TKs9Ei1I8EJkOD7R3RidM22eqeR0TCI vps-hub@vps-hub (Dann keeper host reads; added 2026-12-13)"
      # The operator's own key, so the box is never enterable ONLY by its builder. A home that
      # only one key can open is a single point of failure, and he paid for it.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHtqrJzIIPFly8MDXpLEZEJ2WArfc5lSiCHxGTJnL8DY djbclark@djbclarks-MacBook-Air.local"
      # `defeat` pulls the off-host backup repository files FROM here (djbclark's ruling
      # 2026-11-29: `defeat` is interim and carries no services, only stored files, so the pull
      # runs there and this host holds no credential that can reach his Mac). `restrict` is enough
      # and is deliberate: rsync needs no pty and no forwarding, and the direction of the
      # credential is the point — this key buys `defeat` nothing it does not already have, while
      # the reverse would let a root-equivalent VPS account read his entire home over sftp.
      "restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBdb2pAbzcgwKAPwi6pZ+4OluAbhXPN4/4pUEI3XauU7 defeat-pull@defeat.local"
      # `bigmac` is the approved durable puller for the off-host backup copy (djbclark 2026-12-31,
      # Daniel's backup directive via #520: defeat is interim, bigmac is the 24/7 AC Mac). Same
      # direction as the defeat key — this host holds no credential that can reach the Mac — and a
      # tighter command: rrsync read-only rooted at /var/backups/restic, source-pinned to bigmac's
      # overlay address, so the key cannot read anything else or write at all. Supersedes the
      # defeat-pull line above, which is kept until the bigmac pull is verified live (delete it in
      # the verification commit, not this one).
      "restrict,from=\"100.97.8.124\",command=\"/run/current-system/sw/bin/rrsync -ro /var/backups/restic\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJuMoI8JSJFNDx9xqwT4avncEw1c3pkxWVThsatLGUL8 bigmac-dann-backup-pull"
      # `vps-hub` runs the site's checks (dann-web-checks.timer, 2026-12-03): its liveness and cadence passes
      # need no access here at all — they only fetch the public URL — but the inbox doorbell has to see whether
      # a message is waiting, and ssh is the only read path the intake has by design.
      #
      # So this key can do exactly one thing: list one directory's names. `command=` fixes the only command
      # the server will run, so the client's argv is ignored; `restrict` removes pty, forwarding, agent and
      # sftp, so there is no file transfer and no shell. Message *contents* are never readable through it —
      # `ls` prints names. The check reads names and nothing else, which is the same promise the check makes
      # in its own docstring; this line is what makes that promise structural rather than a matter of code
      # review. Added 2026-12-04 at djbclark's direction (he chose this over a names-only HTTP endpoint).
      "command=\"ls -1 /var/lib/dann-web/inbox\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINBbcHYW/+/iL/b9D9PuBUuhH5/GA0LmimB9GZzO6HU0 dann-web-checks@vps-hub"
      # The reading key: print ONE message from the inbox, by name, and nothing else. The doorbell key lists
      # names; this one opens a letter. The script validates the name against the shape the intake writes,
      # allows only the `read/` prefix, and re-checks after resolution that the target is inside the inbox — so
      # this key cannot read any other file on the host, follow a planted symlink, or be talked into a path.
      "command=\"/etc/dann-web/read-inbox.sh\",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINTSMpZvhqRhLzFADrEHUG1OSTU/+I726Q7SPe2qErXA dann-web-read@vps-hub"
    ];
  };
  # No local password exists to type, so wheel must not demand one. This is what makes the
  # account root-equivalent — see the note above, which is the accurate version.
  security.sudo.wheelNeedsPassword = false;

  # Root keeps a key too: nixos-anywhere deploys as root, and the operator's existing
  # automation key is what the rest of the fleet uses.
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFfX1Tx7KsxguMq3jCKJI/blGze2lHFxWJ5UrTnj7d3d dann-vps@dann.dclark.us"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKaWfTezsujYpykja7WRikq6jjw3r5vKgcO8o1nSaNoB djbclark@vps-primary-automation"
  ];

  # ── Nix ──────────────────────────────────────────────────────────────────────────────
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;

  # The host builds its configuration from git, exactly like vps-primary: the flake in this
  # repo, on a promotion branch, applied by the 04:00 run or `systemctl start nixos-upgrade`.
  # Use a registry name: the auto-upgrade module inserts the flake reference into
  # its shell script without quoting, where the URL's "&" would split the command.
  nix.registry.dann-config.to = {
    type = "git";
    url = "https://github.com/djbclark/site-dann";
    ref = "deploy-dann";
    dir = "nixos";
  };

  system.autoUpgrade = {
    enable = true;
    operation = "switch";
    # The host's own site, not djbclark's: the dann-config registry entry is what makes
    # site-dann the source of record after the 2026-10-28 split. It must name THIS repo; pointing it back at
    # site-djbclark/deploy-dann would resurrect that repo's retirement trampoline and flip
    # the host between two configs on alternate nights.
    flake = "dann-config#dann";
    upgrade = false;
    dates = "04:00";
    randomizedDelaySec = "45min";
    fixedRandomDelay = true;
    persistent = true;
    allowReboot = true;
    rebootWindow = {
      lower = "03:00";
      upper = "05:00";
    };
  };

  # ── Secrets: sops-nix with age ────────────────────────────────────────────────────────
  # The house standard (docs/nixos-in-git.md §4). Only CIPHERTEXT is committed; this repo is
  # public, which is safe because an age public key encrypts but cannot decrypt.
  #
  # The host's private age key was generated ON the host on 2026-10-25 and has never been
  # transmitted: /var/lib/sops-nix/key.txt, mode 0600, root-owned. It is not in git anywhere.
  # Public key (in .sops.yaml): age1kpu8804m763x7aet9pwhm92k4h44qmk34xmxg3yynhdsct5f4pfqrv548p
  #
  # LEAST PRIVILEGE IS THE POINT (main instance's ruling, 2026-10-25): this host holds only the
  # credentials its own work needs, NOT the operator's full set. A file store holding three
  # scoped credentials is a smaller exposure than a perfect boundary holding all of them, so the
  # rule is that a secret is added here only when a service on THIS host actually consumes it.
  sops = {
    age.keyFile = "/var/lib/sops-nix/key.txt";
    defaultSopsFile = ./secrets/dann.yaml;
    defaultSopsFormat = "yaml";
    # Validate the secret declarations against the encrypted file at evaluation time, so a
    # renamed or removed key is caught before the switch rather than at activation.
    validateSopsFiles = true;

    # Each secret is declared with its consumer's identity and mode.
    #
    # `sops_probe` is a CANARY, and it is deliberately permanent rather than a one-off test. It
    # proves encrypt -> commit -> deploy -> decrypt end to end, so a break in the sops path shows up
    # here (`/run/secrets/sops_probe` missing or empty) rather than silently waiting for the first
    # real credential to fail. An earlier comment said to remove it once a real secret had been
    # through the same path; on reflection that would delete the only canary and make a future
    # failure invisible, so it stays.
    # The daily `pool-verify` run now looks at it: nixos/dann/verify-pools.sh asserts the file
    # exists and is non-empty, so a break fails that run rather than waiting to be noticed. It is
    # now one of eight secrets that run checks daily (every secret this host declares: this one,
    # the four `poolSecrets` and the three in sudo-secretspec.nix, listed once in `sops_report`),
    # not the only one.
    secrets."sops_probe" = {
      owner = "dann";
      group = "users";
      mode = "0400";
    };
  };

  environment.systemPackages = with pkgs; [
    vim
    git
    python3
    curl
    htop
    # age is here so the operator (or a future session) can inspect or re-key without a nix shell.
    age
    sops
    # rrsync (its own nixpkgs package — base rsync does not ship it) is the read-only rsync server
    # the bigmac backup-pull key is command-locked to at /run/current-system/sw/bin/rrsync.
    rrsync
  ];

  services.journald.extraConfig = "SystemMaxUse=200M";

  # The state version records when the machine was created, not which channel it follows.
  # nixos-anywhere installed 26.05 on 2026-10-25. Do not bump this to track an upgrade.
  system.stateVersion = "26.05";
}

