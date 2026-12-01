# The entity's four gifted AI pools, served from the entity's own host.
#
# Green light: dann-fa83e3d72734 (lead, 2026-10-27) — Option A, the declarative NixOS module
# (`nixosModules.default` from github:djbclark/hermes-agent), never the `curl | bash` installer.
# Plan and per-pool verification: keeper-8a2199e643f6, correction keeper-888dbe4481fd.
#
# WHY THE CREDENTIALS LIVE IN /run/secrets AND NOT HERE: this repo is public and the Nix store is
# world-readable. The four API keys come from sops (`nixos/dann/secrets/pools.yaml`, encrypted to
# two age recipients per `.sops.yaml`: the host's own key, age1kpu8804m…, and djbclark's
# break-glass key, age168ewnmnc…, added in af2193f so the file can be decrypted without the host;
# its private half lives in a vault off the host) and reach Hermes as *runtime* paths in
# `environmentFiles`, which the
# module's activation appends to $HERMES_HOME/.env. Nothing secret reaches the store.
#
# WHY EACH SECRET FILE IS A `NAME=value` LINE RATHER THAN A BARE VALUE: `environmentFiles` wants
# .env syntax, so storing the assignment next to the value keeps one file per credential (rotating
# one key touches one line), needs no `sops.templates`/`sops.placeholder` indirection, and keeps
# every declared file self-describing. Verified shape of that option in nix/moduleCommon.nix:292.
#
# POOL POLICIES (binding, per the pool task):
#   1. opencode-go pools follow ~/src/djbclark-ade/config/go-model-policy.json. The routine tier is
#      exposed here and the advisory tier is NOT: with no gating in front of them, listing advisory
#      ids would invite an advisory-class call at routine effort. The one policy id Go does not
#      serve (`deepseek-v4-flash`) is absent rather than listed-and-404.
#   2. The two Go subscriptions are separate provider entries (`opencode-go-<account>`) so their
#      usage windows are counted apart. Naming them `opencode-go*` is what routes them through the
#      family's per-model api_mode, /v1 normalisation and `x-opencode-session` header
#      (hermes_cli/models.py:2527, agent/opencode_affinity.py).
#   3. The unlabelled `OPENCODE_GO_API_KEY` in the Mac vault is deliberately NOT here: the lead
#      retired it (it duplicates one of the two labelled accounts) — dann-fa83e3d72734 §2.
#   4. clinepass model ids are `cline2-pass/*` for pools 3-4: the `cline-pass/*` namespace 404'd on
#      this relay when probed 2026-10-27 from the Mac. By 2026-12-01 `cline-pass/*` answered 200 for
#      every key, and pool 6 (dclark.us) is pass-entitled ONLY there: see `clinePassModels`.
{ config, lib, ... }:

let
  # Routine tier ∩ the 38 ids the Go relay actually serves (catalogue pulled 2026-10-27 — both
  # keys return the identical list). 13 of the policy's 14.
  goRoutineModels = [
    "deepseek-v4.1-flash"
    "minimax-m3"
    "minimax-m3.1-flash"
    "glm-5.3-flash"
    "gpt-6-luna"
    "gpt-5.6-luna"
    "claude-haiku-5-5"
    "mimo-v2.6-flash"
    "mimo-v2.5"
    "qwen3.7-plus"
    "longcat-2.0"
    "hy3"
    "beam-free"
  ];

  # The list the Mac's working `cline2` provider block carries (the Go policy does not govern these;
  # clinepass is a separate product).
  clineModels = [
    "cline2-pass/kimi-k3"
    "cline2-pass/kimi-k2.7-code"
    "cline2-pass/kimi-k2.6"
    "cline2-pass/deepseek-v4-pro"
    "cline2-pass/deepseek-v4-flash"
    "cline2-pass/glm-5.2"
    "cline2-pass/mimo-v2.5-pro"
    "cline2-pass/mimo-v2.5"
    "cline2-pass/minimax-m3"
    "cline2-pass/qwen3.7-max"
    "cline2-pass/qwen3.7-plus"
  ];

  # The dclark.us account (pool 6, 2026-12-01) is NOT entitled to `cline2-pass/*`: from the host that
  # namespace answered HTTP 402 insufficient_credits (it bills Cline Credits) while `cline-pass/*` answered
  # 200. The two older accounts still answer 200 on `cline2-pass/*`, so only pool 6 uses this list.
  # Ids from djbclark-ade pi-extensions/clinepass/models.json (text/tool models).
  clinePassModels = [
    "cline-pass/deepseek-v4.1-flash"
    "cline-pass/deepseek-v4.1-flash-1017"
    "cline-pass/deepseek-v4-pro"
    "cline-pass/kimi-k3.1-pro"
    "cline-pass/kimi-k3"
    "cline-pass/glm-5.3"
    "cline-pass/glm-5.3-flash"
    "cline-pass/mimo-v2.6-pro"
    "cline-pass/mimo-v2.6-flash"
    "cline-pass/minimax-m3.1-flash"
    "cline-pass/minimax-m3"
    "cline-pass/qwen3.8-max"
    "cline-pass/qwen3.7-max"
    "cline-pass/qwen3.7-plus"
  ];

  # One sops secret per credential, named after the environment variable it carries: the sops key
  # IS the env var name in secrets/pools.yaml, and its VALUE is the `NAME=value` line itself, so
  # the file needs no key/value indirection and stays readable when decrypted by hand.
  # FLAT NAMES ON PURPOSE: the name is also the /run/secrets/... path segment, and a flat name
  # cannot be misread as a nested lookup inside the YAML.
  poolSecrets = [
    "OPENCODE_GO_API_KEY_DJBCLARK"
    "OPENCODE_GO_API_KEY_TECHNOEUPHORA"
    "CLINE_API_KEY"
    "CLINE_PASS_KEY_2_TE"
    "OPENCODE_GO_API_KEY_DCLARKUS"
    "CLINE_API_KEY_DCLARKUS"
  ];
in
{
  # Declared HERE, next to the one consumer, rather than in configuration.nix: the rule in that
  # file's sops comment is that a secret is added only when a service on this host consumes it, and
  # this module is that service. All four live in one encrypted file so rotation is one `sops` edit.
  # root-owned 0400 is enough: only the module's system.activationScripts reads them, as root, to
  # write $HERMES_HOME/.env once per activation. The service itself reads .env, not these files.
  sops.secrets = lib.genAttrs poolSecrets (_: {
    sopsFile = ./secrets/pools.yaml;
    owner = "root";
    group = "root";
    mode = "0400";
  });

  # `dann` is in the service group so the CLI running as `dann` can reach the tree it has been
  # pointed at. `addToSystemPackages` exports HERMES_HOME system-wide, and the module makes that
  # tree hermes:hermes 2770 and config.yaml 0660 (measured live: config.yaml 0660 root:hermes), so
  # without membership `dann` cannot enter or read it. Membership does NOT reach `.env`: the module
  # installs it 0640, but it is 0600 hermes:hermes on the live host (measured 2026-11-01; the
  # mechanism that tightens it was not established), so a `dann` CLI call that loads it is refused
  # (AGENTS.md rule 3) and pool checks run as the `hermes` user instead. The module only adds this
  # membership itself in CONTAINER mode (nixosModules.nix:383), so native mode has to say it.
  users.users.dann.extraGroups = [ config.services.hermes-agent.group ];

  services.hermes-agent = {
    enable = true;

    # Puts `hermes` on the system PATH with HERMES_HOME pointing at the gateway's state dir, so a
    # shell session and the service share config, sessions and skills instead of splitting into two
    # installations. The per-pool verification does not use this from `dann`: pool-verify.service
    # runs as `hermes` (pool-verify.nix), the user that can read `.env`.
    addToSystemPackages = true;

    # NO `extraDependencyGroups`: the option overrides the package (moduleCommon.nix:679) to a
    # variant containing ONLY the named groups, and `packages.default` here is `full`, which
    # already carries every group (boto3 included) from uv.lock. Naming one would swap a cached
    # package for an uncached, narrower one. Let the default stand.

    environmentFiles = map (name: config.sops.secrets."${name}".path) poolSecrets;

    settings = {
      # Routine default, per go-model-policy.json. Advisory work belongs on the clinepass
      # entries until real gating exists.
      model = {
        provider = "opencode-go-djbc";
        default = "deepseek-v4.1-flash";
      };

      # Resilience across the pools rather than across vendors: each fallback is a routine-tier
      # model on a different subscription, so a spent window moves the run, not the cost class.
      fallback_providers = [
        {
          provider = "opencode-go-technoeuphora";
          model = "deepseek-v4.1-flash";
        }
        {
          provider = "cline-djbclark";
          model = "cline2-pass/deepseek-v4-flash";
        }
        {
          provider = "cline-technoeuphora";
          model = "cline2-pass/deepseek-v4-flash";
        }
        {
          provider = "opencode-go-dclarkus";
          model = "deepseek-v4.1-flash";
        }
        {
          provider = "cline-dclarkus";
          model = "cline-pass/deepseek-v4.1-flash";
        }
      ];

      providers = {
        # ── Pool 1: opencode-go, djbclark account ──────────────────────────────────────
        # NO `transport`/`api_mode` ON THE GO ENTRIES, ON PURPOSE. Setting one makes
        # `runtime_provider_custom.py` skip the OpenCode family's per-model api_mode derivation
        # (`if family is not None and not custom_provider.get("api_mode")`) and pin the whole entry
        # to one wire — a 503 for any model on the other surface. Leaving it unset lets the family
        # pick chat_completions vs responses per model and normalise the /v1 suffix.
        opencode-go-djbc = {
          name = "OpenCode Go (djbclark)";
          base_url = "https://opencode.ai/zen/go/v1";
          key_env = "OPENCODE_GO_API_KEY_DJBCLARK";
          default_model = "deepseek-v4.1-flash";
          discover_models = false;
          models = goRoutineModels;
        };

        # ── Pool 2: opencode-go, technoeuphora account ─────────────────────────────────
        opencode-go-technoeuphora = {
          name = "OpenCode Go (technoeuphora)";
          base_url = "https://opencode.ai/zen/go/v1";
          key_env = "OPENCODE_GO_API_KEY_TECHNOEUPHORA";
          default_model = "deepseek-v4.1-flash";
          discover_models = false;
          models = goRoutineModels;
        };

        # ── Pool 3: clinepass, djbclark account ────────────────────────────────────────
        cline-djbclark = {
          name = "Cline (djbclark)";
          api = "https://api.cline.bot/api/v1";
          key_env = "CLINE_API_KEY";
          transport = "chat_completions";
          default_model = "cline2-pass/deepseek-v4-flash";
          discover_models = false;
          models = clineModels;
        };

        # ── Pool 4: clinepass, technoeuphora account ───────────────────────────────────
        cline-technoeuphora = {
          name = "Cline (technoeuphora)";
          api = "https://api.cline.bot/api/v1";
          key_env = "CLINE_PASS_KEY_2_TE";
          transport = "chat_completions";
          default_model = "cline2-pass/deepseek-v4-flash";
          discover_models = false;
          models = clineModels;
        };

        # ── Pool 5: opencode-go, dclark.us account (added 2026-12-01, djbclark) ─────────
        opencode-go-dclarkus = {
          name = "OpenCode Go (dclarkus)";
          base_url = "https://opencode.ai/zen/go/v1";
          key_env = "OPENCODE_GO_API_KEY_DCLARKUS";
          default_model = "deepseek-v4.1-flash";
          discover_models = false;
          models = goRoutineModels;
        };

        # ── Pool 6: clinepass, dclark.us account (added 2026-12-01, djbclark) ───────────
        cline-dclarkus = {
          name = "Cline (dclarkus)";
          api = "https://api.cline.bot/api/v1";
          key_env = "CLINE_API_KEY_DCLARKUS";
          transport = "chat_completions";
          default_model = "cline-pass/deepseek-v4.1-flash";
          discover_models = false;
          models = clinePassModels;
        };

        # A fifth pool, AWS Bedrock (the built-in `bedrock` provider, `us.meta.llama4-scout-17b-
        # instruct-v1:0`), was DROPPED 2026-11-01 on djbclark's instruction: its token
        # (AWS_BEARER_TOKEN_BEDROCK) returned HTTP 403 "Authentication failed" from
        # bedrock-runtime.us-east-1, and the daily verify had been passing only because the default
        # fallback chain answered. Its ciphertext entry is deliberately LEFT in secrets/pools.yaml:
        # that file can only be edited where an age recipient's private key lives (the host), so
        # removing the key is a separate `sops` edit for whenever someone wants it. An undeclared
        # extra key in a sops file is inert.
      };

      # The host is not a chat endpoint: no messaging platform is configured, so the gateway starts
      # and idles, and work arrives through the CLI. Left at defaults deliberately.
    };
  };

  # A planned stop (systemctl stop/restart, reboot) must not read as a crash. The gateway treats a
  # SIGTERM with no planned-stop marker as an external kill and exits 1 (gateway/run.py
  # `_start_gateway_make_shutdown_signal_handler`), so every stop logged status=1/FAILURE. Upstream's
  # own `hermes gateway install` unit marks it with this same ExecStop (hermes_cli/gateway.py
  # `generate_systemd_unit`) but the NixOS module omits it. ExecStop ALSO runs after a crash or an
  # external kill (systemd.service(5)); it is harmless then only because systemd has unset $MAINPID
  # and the helper deliberately has no PID-file fallback, so a real crash still fails. Never pass it
  # a PID argument or add a fallback: that would mark a dead or reused PID's stop as planned.
  # `-P` keeps the cwd (the agent's writable workspace) off sys.path, so a stray utils.py there
  # cannot shadow the helper's imports. `-` ignores a failure of the helper itself, as upstream
  # does; it always exits 0 anyway.
  systemd.services.hermes-agent.serviceConfig.ExecStop =
    "-${config.services.hermes-agent.package.hermesVenv}/bin/python3 -P -m gateway.systemd_stop_mark";
}
