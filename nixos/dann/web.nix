# web — Dann's own site, served from this host.
#
# Why it is here: the site's source is a private repository (frdminc/techno-euphora, `projects/dann-web`),
# and a personal site that exists only on the operator's laptop is not published. This module is the
# *serving* half: a static file server on loopback and an intake, published on the tailnet by Caddy on
# the tailnet addresses only — `tailscale serve` until 2026-12-20, Caddy since, because a *custom domain*
# cannot use Tailscale's certificates (measured: `tailscale cert dann.technoeuphora.org` refuses; it
# issues only for `*.ts.net`). The tailnet is still the boundary: no public listener, no Funnel.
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
  # Dann's own domain (registered 2026-12-18). DNS is Cloudflare; the A/AAAA records point at these
  # tailnet addresses, so it is reachable from the tailnet and nowhere else.
  domain = "dann.technoeuphora.org";
  # Caddy binds THESE, never 0.0.0.0: the host has a public interface, and the site is tailnet-only.
  tailnetAddrs = [ "100.98.49.31" "fd7a:115c:a1e0::683a:3120" ];
  waitTailnetAddrs = pkgs.writeShellScript "caddy-wait-tailnet-addrs" ''
    for attempt in $("${pkgs.coreutils}/bin/seq" 120); do
      addrs=$("${pkgs.iproute2}/bin/ip" -o addr show dev tailscale0 -tentative 2>/dev/null || true)
      missing=()
      for addr in ${lib.escapeShellArgs tailnetAddrs}; do
        if ! "${pkgs.gnugrep}/bin/grep" -Fq " $addr/" <<< "$addrs"; then
          missing+=("$addr")
        fi
      done
      if (( ''${#missing[@]} == 0 )); then
        exit 0
      fi
      "${pkgs.coreutils}/bin/sleep" 0.5
    done

    printf 'Timed out waiting for tailscale0 addresses: %s\n' "''${missing[*]}" >&2
    exit 2
  '';
  # Where the ts.net certificate is put in a form Caddy can read (Tailscale keeps its copy root-only).
  tsnetCertDir = "/var/lib/dann-web/tls";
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
    # Caddy reads the ts.net certificate pair from here; root:caddy 0640 so only Caddy can.
    "d ${tsnetCertDir} 0750 root caddy -"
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

  # ── publication: Caddy on the tailnet addresses, TLS for both names ─────────────────────────────────
  # Replaces the `tailscale serve` mapping that owned :443 until 2026-12-20. Two names, two certificates:
  #
  #   * `domain` — Let's Encrypt via ACME **DNS-01** against Cloudflare. The token is a sops secret handed
  #     to the ACME service as a systemd credential, never an environment variable on a command line.
  #     (djbclark, 2026-12-19: reuse the existing token — it can edit several zones, which is why it is
  #     recorded here rather than described as scoped.)
  #   * `hostname` — the ts.net name keeps working, with the certificate Tailscale issues for it, copied
  #     into a path Caddy can read.
  #
  # Both proxy to the same loopback backends the tailscale-serve mapping used: `/reach/intake` to the
  # intake, everything else to the static server. `openFirewall = false` and an explicit `bind` matter:
  # without them Caddy would listen on 0.0.0.0 and publish the site on the host's public address.
  sops.secrets.CF_DNS_API_TOKEN = {
    sopsFile = ./secrets/web.yaml;
    mode = "0400";
  };

  security.acme = {
    acceptTerms = true;
    certs.${domain} = {
      email = "technoeuphora@gmail.com";
      dnsProvider = "cloudflare";
      credentialFiles."CF_DNS_API_TOKEN_FILE" = config.sops.secrets.CF_DNS_API_TOKEN.path;
      # Caddy runs as its own user and must read the key. `group` is the whole mechanism in this nixpkgs:
      # the build gate rejected `allowKeysForGroup` as an option that "no longer has any effect — all certs
      # are readable by the configured group" (measured 2026-12-20, first deploy attempt).
      group = "caddy";
      reloadServices = [ "caddy.service" ];
    };
  };

  # Tailscale's certificate for the ts.net name, in a form Caddy can read. Prefers what tailscaled has
  # already fetched and falls back to asking Tailscale; a transient API failure must not take TLS down,
  # because the site would then be unreachable at BOTH names.
  systemd.services.dann-web-tsnet-cert = {
    description = "Put the ts.net certificate where Caddy can read it";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    before = [ "caddy.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = 10;
    };
    script = ''
      set -eu
      install -d -m 0750 -o root -g caddy ${tsnetCertDir}
      if ! ${pkgs.tailscale}/bin/tailscale cert \
             --cert-file ${tsnetCertDir}/tsnet.crt \
             --key-file ${tsnetCertDir}/tsnet.key ${hostname}; then
        echo "tailscale cert failed; using the pair tailscaled already holds" >&2
        install -m 0640 -o root -g caddy "/var/lib/tailscale/certs/${hostname}.crt" ${tsnetCertDir}/tsnet.crt
        install -m 0640 -o root -g caddy "/var/lib/tailscale/certs/${hostname}.key" ${tsnetCertDir}/tsnet.key
      fi
      chown root:caddy ${tsnetCertDir}/tsnet.crt ${tsnetCertDir}/tsnet.key
      chmod 0640 ${tsnetCertDir}/tsnet.crt ${tsnetCertDir}/tsnet.key
    '';
  };
  systemd.timers.dann-web-tsnet-cert = {
    description = "Weekly: refresh the ts.net certificate";
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "weekly"; Persistent = true; RandomizedDelaySec = "2h"; };
  };

  services.caddy = {
    enable = true;
    # The site is tailnet-only: opening 80/443 would publish it on the host's public address.
    openFirewall = false;
    virtualHosts.${domain} = {
      listenAddresses = tailnetAddrs;
      # NOT `useACMEHost`: that generates `tls …/cert.pem …/key.pem`, and this nixpkgs' ACME module writes
      # the LEAF ALONE to cert.pem (fullchain.pem carries the intermediate). Serving the leaf gives every
      # client "unable to get local issuer certificate" — measured 2026-12-20 on the live host: cert.pem
      # held 1 certificate, fullchain.pem 2, and `curl` failed with ssl_verify=20 while the ts.net name
      # (whose cert file is a full chain) returned 200. So the chain file is named explicitly here.
      extraConfig = ''
        tls /var/lib/acme/${domain}/fullchain.pem /var/lib/acme/${domain}/key.pem
        @intake path /reach/intake
        reverse_proxy @intake 127.0.0.1:${toString intakePort}
        reverse_proxy 127.0.0.1:${toString port}
      '';
    };
    virtualHosts.${hostname} = {
      listenAddresses = tailnetAddrs;
      extraConfig = ''
        tls ${tsnetCertDir}/tsnet.crt ${tsnetCertDir}/tsnet.key
        @intake path /reach/intake
        reverse_proxy @intake 127.0.0.1:${toString intakePort}
        reverse_proxy 127.0.0.1:${toString port}
      '';
    };
  };

  # tailscaled can report started before tailscale0 has both addresses. ExecStartPre waits up to
  # about 60 seconds for them and exits 2 on timeout so the module's Restart = "on-failure" retries.
  # The module's RestartPreventExitStatus = 1 still suppresses retries when Caddy itself exits 1.
  systemd.services.caddy = {
    after = [ "tailscaled.service" "dann-web-tsnet-cert.service" "acme-${domain}.service" ];
    wants = [ "dann-web-tsnet-cert.service" "acme-${domain}.service" ];
    serviceConfig.ExecStartPre = [ "${waitTailnetAddrs}" ];
    serviceConfig.RestartSec = lib.mkForce 5;
  };
}
