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
  # The harness's provider definition: clinepass is an OpenAI-compatible chat_completions endpoint, so
  # opencode reaches it through its generic openai-compatible provider. No secret lives here — the key
  # is read from the daemon's environment, which comes from sops above.
  systemd.tmpfiles.rules = [
    "d /home/dann/.config 0755 dann users -"
    "d /home/dann/.config/opencode 0700 dann users -"
    "C /home/dann/.config/opencode/opencode.json 0600 dann users - ${pkgs.writeText "opencode-clinepass.json" (builtins.toJSON {
      "$schema" = "https://opencode.ai/config.json";
      provider.clinepass = {
        npm = "@ai-sdk/openai-compatible";
        name = "Cline (technoeuphora)";
        options = {
          baseURL = "https://api.cline.bot/api/v1";
          apiKey = "{env:CLINE_PASS_KEY_2_TE}";
        };
        models = {
          "cline2-pass/deepseek-v4-flash" = { name = "DeepSeek V4 Flash (clinepass)"; };
          "cline2-pass/deepseek-v4-pro" = { name = "DeepSeek V4 Pro (clinepass)"; };
        };
      };
    })}"
  ];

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
      # The harness a Phase B seat runs on. Paseo discovers provider binaries on this PATH, and
      # nixpkgs ships it, so the install is declarative rather than an npm -g into a home directory
      # that a rebuild would silently lose.
      pkgs.opencode
    ];

    # The clinepass key, handed to the daemon (and therefore to every agent) without ever putting the
    # value in the Nix store. The sops-rendered file is ALREADY in `KEY=value` form — a pool secret's
    # value is the whole `CLINE_PASS_KEY_2_TE=sk_…` line, not a bare key — so systemd can consume it as
    # an EnvironmentFile directly. That is worth stating plainly: reading that file and using it as a
    # credential without stripping the prefix yields a 401 that looks exactly like a dead key
    # (2026-11-29, and I reported it as one).
    environmentFile = config.sops.secrets.CLINE_PASS_KEY_2_TE.path;
  };
}
