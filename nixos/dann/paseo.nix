# Paseo on dann — Phase A of the thought-threads goal
#
# docs/entity-home/GOAL_thought-threads-on-the-host.md in techno-euphora is the reason this exists:
# the entity's seats have lived only on the operator's laptop, so plurality stopped when the laptop
# slept. Phase A is the daemon and nothing else — no seat is started here, because which thread comes
# first and what credential it may spend are the lead's and the operator's calls, not this file's.
#
# THE FLEET RULES ARE NOT RE-DERIVED HERE (`site-djbclark` docs/paseo.md, djbclark 2026-10-18):
#   * one daemon per host on port 7263;
#   * loopback-bound, published on the tailnet with `tailscale serve --https=7263`;
#   * NEVER funnel — Paseo runs commands for anyone who reaches it, so a funnel would be a public,
#     unauthenticated command surface;
#   * no daemon password and no relay: the tailnet is the boundary.
{ config, lib, pkgs, ... }:

{
  services.paseo = {
    enable = true;
    # `package` is left to the module's default, which is the flake's own hash-pinned paseo-bin —
    # naming it here would require threading the flake input into this module for no gain.

    # Runs as `dann`, the fleet pattern: state in /home/dann/.paseo, and the agents inherit this
    # user's logins and PATH. Stated plainly because it matters: `dann` is root-equivalent on this
    # host (wheel + NOPASSWD), so a seat started here is a root-equivalent agent — exactly as the
    # Mac seats are on the Mac. That is the accepted shape, not an oversight.
    user = "dann";

    # Tailnet-only publication. `tailscaleServe` runs `tailscale serve --https=<port>`, never funnel.
    hostnames = [ "dann.greyhound-sidemirror.ts.net" ];
    tailscaleServe.enable = true;

    # Explicitly off, and both are the module's defaults — stated so a later reader does not have to
    # check whether they were considered.
    relay.enable = false; # no app.paseo.sh relay: the tailnet is the boundary
    speech.enable = false; # voice downloads ~200 MB of models at startup

    # A daemon plus whatever agents it starts, capped together. This host also runs Hermes and the
    # pool verifier, and the module applies these to the daemon AND its agents.
    memoryHigh = "3G";
    memoryMax = "4G";

    # What the agents may use. Deliberately small for Phase A: an advisory seat reads the repo and
    # answers mail. `gh` is NOT here because filing belongs to Phase C, and adding it early would
    # hand a not-yet-reviewed seat the ability to write to GitHub.
    extraPackages = [
      pkgs.git
      pkgs.ripgrep
      pkgs.jq
    ];
  };
}
