# web — Dann's own site, served from this host.
#
# Why it is here: the site's source is a private repository (frdminc/techno-euphora, `projects/dann-web`),
# and a personal site that exists only on the operator's laptop is not published. This module is the
# *serving* half: a static file server on loopback, published on the tailnet with `tailscale serve` —
# the same shape `paseo.nix` uses for the daemon, for the same reason (the tailnet is the boundary, so
# there is no public listener, no certificate to manage and no login form to get wrong).
#
# What it deliberately does NOT do:
#
#   * **no Funnel.** `tailscale serve`, never `tailscale funnel`. Funnel would put a personal site on the
#     open internet from a box whose whole security story is "nothing is published"; that is the
#     operator's decision, not a default a module takes.
#   * **no build here.** Content arrives as already-built static files from the authoring machine
#     (`projects/dann-web/bin/publish` → rsync). The source repository is private and this host holds no
#     credential for it on purpose: a read-only deploy key would be a second thing to rotate for a site
#     that changes when a person is awake anyway. A host that has never been published to serves an
#     honest 404 rather than a plausible stale copy.
#   * **no dynamic anything.** darkhttpd reads files from disk and returns them; there is no database, no
#     CGI, no upload path and nothing to exploit beyond a directory listing (off, see below).
#
# Publishing, from the authoring machine:
#
#     projects/dann-web/bin/publish        # mkdocs build --strict, then rsync into /var/lib/dann-web/site
#
# The site is then at https://dann.greyhound-sidemirror.ts.net/ for anything on the tailnet.
{ config, lib, pkgs, ... }:

let
  siteRoot = "/var/lib/dann-web/site";
  inbox = "/var/lib/dann-web/inbox";
  port = 8100;
  intakePort = 8110;
  # Same tailnet name paseo.nix publishes on; repeated here so a reader does not have to correlate two
  # files to learn the address this appears at.
  hostname = "dann.greyhound-sidemirror.ts.net";
in
{
  # The content directory is owned by `dann`, so the publish rsync needs no sudo on the host and no
  # root-owned files can appear inside it. 0755 because the server runs as a DynamicUser and only needs
  # to read.
  systemd.tmpfiles.rules = [
    "d /var/lib/dann-web 0755 dann users -"
    "d ${siteRoot} 0755 dann users -"
    # 0750: the intake writes here, a `dann` shell reads it, nobody else can. Not 0755 — these are
    # messages from people, not pages.
    "d ${inbox} 0750 dann users -"
  ];

  systemd.services.dann-web = {
    description = "Dann's site: static file server on loopback";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      # `--charset` is NOT a darkhttpd runtime flag (it is a compile-time option): passing it makes the
      # binary print "unknown argument `--charset'" and exit 1 at startup. That builds cleanly and only
      # shows up on the host as a restart loop — measured 2026-12-02 on darkhttpd 1.17, after the first
      # switch. Keep this list to flags the shipped binary accepts.
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.darkhttpd}/bin/darkhttpd"
        siteRoot
        "--port ${toString port}"
        "--addr 127.0.0.1"
        "--index index.html"
        "--no-listing"
      ];
      DynamicUser = true;
      Restart = "always";
      RestartSec = 3;
    };
  };

  # ── the write-only intake ────────────────────────────────────────────────────────────────────────────
  # One file per message, on the site's own origin under /reach/intake. Everything it refuses and
  # everything it records is documented in intake.py's header; the short version is that it is loopback
  # only, capped in four places, and never echoes what it was sent.
  #
  # It runs as `dann` rather than a DynamicUser because the inbox must be readable by a `dann` shell on
  # this host (that is how messages get read) — so the sandbox below is what carries the weight instead:
  # ProtectSystem=strict, one writable path, loopback-only network, and a memory cap.
  environment.etc."dann-intake/intake.py".source = ./intake.py;

  # The forced command behind the publishing key (see the authorised-keys entry in configuration.nix):
  # replace the site's files from a tar stream, restart the server, refuse anything that is not a site.
  environment.etc."dann-web/deploy-site.sh" = {
    source = ./deploy-site.sh;
    mode = "0755";
  };

  # The forced command behind the reading key: print one message, by validated name.
  environment.etc."dann-web/read-inbox.sh" = {
    source = ./read-inbox.sh;
    mode = "0755";
  };

  systemd.services.dann-intake = {
    description = "Dann's site: write-only message intake (loopback)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -B /etc/dann-intake/intake.py";
      User = "dann";
      Group = "users";
      Restart = "always";
      RestartSec = 3;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ inbox ];
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      IPAddressAllow = [ "localhost" ];
      IPAddressDeny = [ "any" ];
      MemoryMax = "128M";
      TasksMax = 64;
      Environment = [ "DANN_INTAKE_PORT=${toString intakePort}" "DANN_INTAKE_DIR=${inbox}" ];
    };
  };

  # Tailnet publication. Modelled exactly on the unit the paseo module generates
  # (`paseo-tailscale-serve-7263.service`, read off the live host 2026-12-01): wait for the daemon to be
  # up, then `serve --bg`, with a bounded retry because tailscaled is often not ready when a switch
  # starts. `off` on stop so disabling this module really unpublishes it.
  systemd.services.dann-web-tailscale-serve-443 = {
    description = "Serve Dann's site on the tailnet over HTTPS port 443";
    wantedBy = [ "multi-user.target" ];
    wants = [ "dann-web.service" "dann-intake.service" ];
    after = [ "tailscaled.service" "dann-web.service" "dann-intake.service" ];
    # BindsTo stops this unit when tailscaled stops; PartOf ALSO restarts it when tailscaled restarts, so the
    # `serve` mapping is re-applied after a tailscale upgrade or daemon restart.
    #
    # MEASURED 2026-12-01, and it corrects what this comment first claimed: `tailscale serve` configuration
    # is PERSISTED by tailscaled (in /var/lib/tailscale), so it survives a daemon restart on its own. After
    # `systemctl restart tailscaled` both this mapping and paseo's (whose unit has BindsTo but no PartOf)
    # were still served and both units were still active. So PartOf is cheap insurance for the case where
    # the daemon's state is gone (a rebuild, a reset, a wiped state dir), NOT a fix for an observed outage.
    # Do not re-derive "the mapping is lost on restart" from the unit file alone — it is not true here.
    bindsTo = [ "tailscaled.service" ];
    partOf = [ "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStartPre = "${pkgs.coreutils}/bin/timeout 120 ${pkgs.bash}/bin/sh -c "
        + "'until ${pkgs.tailscale}/bin/tailscale status >/dev/null 2>&1; do sleep 1; done'";
      # Two mappings on one HTTPS port: `/` is the static site, `/reach/intake` is the write-only intake.
      # Verified after the fact rather than assumed — a unit that reports success while half of its work
      # failed is the failure mode this repo keeps paying for. (Measured 2026-12-02: both mappings
      # coexist; adding a path does not replace the root.)
      ExecStart = "${pkgs.bash}/bin/sh -c "
        + "'ts=${pkgs.tailscale}/bin/tailscale; "
        + "for i in 1 2 3 4 5 6; do $ts serve --bg --https=443 http://127.0.0.1:${toString port} && break; sleep $i; done; "
        + "for i in 1 2 3 4 5 6; do $ts serve --bg --https=443 --set-path=/reach/intake "
        + "http://127.0.0.1:${toString intakePort} && break; sleep $i; done; "
        + "$ts serve status | grep -q 'proxy http://127.0.0.1:${toString port}' "
        + "&& $ts serve status | grep -q 'proxy http://127.0.0.1:${toString intakePort}' "
        + "|| exit 1'";
      ExecStop = "${pkgs.bash}/bin/sh -c "
        + "'for i in 1 2 3 4 5 6; do ${pkgs.tailscale}/bin/tailscale serve --https=443 off "
        + "&& exit 0; sleep $i; done; exit 1'";
    };
  };
}
