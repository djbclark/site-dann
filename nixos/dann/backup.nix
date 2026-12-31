# backup.nix — off-host encrypted backups for `dann.dclark.us` (phased 3-2-1, Phase A).
#
# ⚠ APPEND-ONLY NOT ENFORCED. This module writes an independent second copy; it cannot make that copy
# append-only, because a file-only target has nothing that could refuse a rewrite. Read every use of
# "off-host backup" in this file, in `README.md` and in the daily read as meaning *"a second copy on
# another machine"* and not *"a repository that cannot be damaged from this host"*. Dann 9's language
# ruling, 2026-11-29: the phrase must never appear without this caveat somewhere it cannot be missed.
#
# Implements `docs/off-host-backup/client-dann.md` (techno-euphora) and the design at
# `docs/off-host-backup-design.md` (site-dann, branch `docs/off-host-backup-design`). Read those
# before changing anything here; this header records only the decisions that are easy to undo by
# accident.
#
# WHY THIS EXISTS. The host's only backup today is OVH `automatedBackup`, `rotation: 1` — one
# 24-hour restore point on the same provider, asserted every day by `keeper-marker-read.py` rather
# than hidden. That is the cliff: silent corruption, a deletion noticed after a day, or an OVH
# account failure is unrecoverable. This module adds an off-host repository per scope.
#
# WHAT IS AND IS NOT GUARANTEED, because a successor must not read more into this than it says.
# The design's non-negotiable invariant was **server-enforced append-only**, which was `rest-server`'s
# job. djbclark ruled on 2026-11-29 that `defeat` is interim — it is about to stop being macOS — so it
# carries **no services, only stored files**. Therefore: no append-only server exists yet, and nothing
# that only stores files can enforce one. What this module still guarantees: it **never** prunes, never
# initialises a remote, and never deletes; deletion authority lives on `defeat` with local paths. What it
# does **not** guarantee: that a compromised `dann` could not damage the stored copy through its own
# transport. The strong invariant moves to the NixOS + Incus rebuild, and until then the honest sentence
# in any report is "an independent off-host copy", never "an append-only one".
#
# That interim shape also decides the credential direction. `defeat` **pulls** the repository files with
# `rsync --ignore-existing` (no `--delete`); this host holds no credential that can reach djbclark's Mac,
# and `dann`'s repository files are made group/other-readable after each run so the pull can read them.
# They are restic ciphertext, so that costs no secrecy; the password is in sops, root-only.
#
# Two consequences follow, and they are why `repository` is a plain local path below rather than a URL:

# THE INVARIANT THAT SHAPES EVERY LINE: `dann` may append and read; it may never delete, overwrite or
# prune. So:
#   * `pruneOpts = [ ]` and `initialize = false` on every entry here, deliberately, not by omission;
#   * retention (`--keep-daily 14 --keep-weekly 8 --keep-monthly 6`) runs **off-host** with an
#     administrative credential that does not exist on this machine;
#   * nothing in this file can run `forget` or `prune`.
#
# WHY `repositories` IS AN ATTRSET AND NOT TWO HARD-CODED UNITS. The operator's plan is NixOS + Incus
# on `dann` with two more machines (`HA-THREE-BOXES` in the lead's ledger). "Push to two independent
# targets" then becomes the normal case, and so does "a second host". Adding a target is therefore a
# second *entry* with its own repository URL, tag, timer and secret names — never a rewrite, and never
# a second copy of this logic. Everything below is derived per entry.
#
# WHY THE SECRETS ARE `sops` AND NOT THE `sudo-secretspec` VAULT. The vault holds what the entity
# mutates at runtime (`secretspec-manifest.toml` says so in its own header); a restic password is
# static configuration, and two mutable copies of it would drift. `secrets/backup.yaml` is the single
# source, rendered by sops-nix to `/run/secrets` at activation, `0400 root`.
#
# COMMISSIONING WAS COMPLETED 2026-11-29, AND THIS LIST IS KEPT AS THE RECORD OF WHAT ARMING TAKES —
# undoing one step silently is how a host ends up half-armed. djbclark's ruling of the same day made
# `defeat` a file target only, so there is no `rest-server`, no `--append-only` and no HTTP credential:
# the repository is a local path and the independent copy travels by `rsync --ignore-existing`.
#
#   1. Both repositories exist: `restic init` run **by hand, once**, per scope, with
#      `--password-file /run/secrets/RESTIC_PASSWORD_<SCOPE>` so no value is ever on a command line.
#      `initialize = false` means no unit can create one; `pruneOpts = [ ]` means no unit can prune one.
#   2. `nixos/dann/secrets/backup.yaml` exists and carries **both** names (not four: with no
#      `rest-server` there is no `appendSecret`, so two repositories need two secrets), generated
#      **off this host** and escrowed with djbclark in his own password manager FIRST — a restic
#      password that lives only on the machine being backed up makes the second copy undecryptable
#      when that machine dies. The encrypted file is committed; the plaintext never is, and
#      `backup/generate-passwords.py` writes the escrow copy *before* the encrypted one for exactly
#      that reason, and reuses it rather than minting a second set if it is run twice.
#   3. `sops_report()` in `verify-pools.sh` lists both names and `EXPECTED_BASE_CHECKS` goes 20 → **22**,
#      so the daily check proves placement of every one on every activation. (The count in this file
#      said "four names" and "20 → 24" until 2026-11-29, written for the rest-server shape that the
#      file-target ruling removed; a stale number next to a live one is how the next seat adds the
#      wrong amount.)
#   4. `.github/workflows/secrets-drift.yml` names `nixos/dann/backup.nix` in its module list and reads
#      `declaredPasswordSecrets` — the literal mirror of the derived names, which the assertion in
#      `config.assertions` ties to the derivation, because the guard reads files as text and cannot
#      evaluate `"RESTIC_PASSWORD_${upper name}"`.
#   5. `dann.backup.enable = true;` in `configuration.nix`, promoted to `deploy-dann`, THEN the first
#      run watched by hand — `systemctl start restic-backups-dann-continuity` — before the timer is
#      trusted. A timer that fires at 04:00 on a target nobody has tested is how a backup becomes a
#      quiet lie. The freshness assertion in `keeper-marker-read.py` lands in the SAME commit, so a
#      daily read cannot be green over a copy that never ran.
#
# Deliberate deviation from the design's §6 sketch: the sketch pointed `environmentFile` at a file
# materialised by `backupPrepareCommand`. systemd loads `EnvironmentFile` *before* any `Exec*`, so a
# file written by the prepare hook cannot supply that unit's own environment; the sketch's ordering
# does not work. Here the HTTP credential reaches restic through a sops **template** (rendered at
# activation, `0400 root`), which needs no runtime ordering, and the encryption password through
# `passwordFile` pointing straight at the sops secret. Secret bytes still never touch the Nix store,
# the command line, the journal or the repository URL.
{ config, lib, pkgs, ... }:

let
  cfg = config.dann.backup;
  inherit (lib) mkEnableOption mkIf mkOption types;

  # Names in one place: the sops secrets, the tags and the unit names are all derived from the
  # entries, so a second repository needs no edits outside `repositories`.
  upper = name: lib.toUpper name;

  # The staged payload, one directory per repository, on tmpfs — never on the disk it came from.
  stagePath = name: "${cfg.stageRoot}/${name}";

  # The spec is data, not shell: the same `stage.sh` and `verify.py` read it for both scopes, and it
  # is what the weekly drill checks the restored bytes against.
  specText = repo:
    let
      db = d: "db ${d.source} ${d.name} ${if d.optional then "optional" else "required"}";
      file = f: "file ${f.source} ${f.name} required";
      utf8 = n: "utf8 ${n}";
    in
    lib.concatLines (
      lib.optional (repo.databases != [ ] || repo.files != [ ] || repo.utf8 != [ ])
        "# staged payload for tag '${repo.tag}'"
      ++ map db repo.databases
      ++ map file repo.files
      ++ map utf8 repo.utf8
    );

  specFile = repo: pkgs.writeText "dann-backup-${repo.tag}.spec" (specText repo);

  stageScript = pkgs.writeShellApplication {
    name = "dann-backup-stage";
    runtimeInputs = [ pkgs.coreutils pkgs.sqlite pkgs.gnugrep ];
    text = builtins.readFile ./backup/stage.sh;
  };

  markerScript = pkgs.writeShellApplication {
    name = "dann-backup-marker";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./backup/marker.sh;
  };

  retryScript = pkgs.writeShellApplication {
    name = "dann-backup-retry";
    runtimeInputs = [ pkgs.coreutils pkgs.systemd ];
    text = builtins.readFile ./backup/retry.sh;
  };

  verifyScript = pkgs.writeShellApplication {
    name = "dann-backup-verify";
    runtimeInputs = [ pkgs.restic pkgs.coreutils pkgs.sqlite pkgs.python3 ];
    text = ''
      exec ${pkgs.python3}/bin/python3 ${./backup/verify.py} "$@"
    '';
  };

  # Each entry owns exactly two sops names, both derived: two repositories must never share an
  # encryption password (§2 of the design) and a rename must not quietly keep the old secret.
  secretsFor = repo: [ repo.passwordSecret ] ++ lib.optional (repo.appendSecret != null) repo.appendSecret;

  # Entries whose repository is a URL need the HTTP credential pair; the interim `defeat` shape is a
  # local path and needs nothing but the encryption password.
  httpRepos = lib.filterAttrs (_: repo: repo.appendSecret != null) cfg.repositories;

  # A local-path repository is restic ciphertext on this host's own disk; the pull on `defeat` reads it
  # as `dann`, so the directory and its files must be traversable. Nothing secret becomes exposed.
  localRepoPaths = lib.mapAttrsToList
    (name: repo: repo.repository)
    (lib.filterAttrs (_: repo: lib.hasPrefix "/" repo.repository) cfg.repositories);
  allSecrets = lib.concatMap secretsFor (lib.attrValues cfg.repositories);

  # THE SAME NAMES, ALSO AS A LITERAL, AND THAT IS DELIBERATE. `.github/workflows/secrets-drift.yml`
  # compares the names a module DECLARES against the names `sops_report()` in `verify-pools.sh`
  # verifies, by reading the files as text — it has no Nix evaluation, by design. A name built by
  # `"RESTIC_PASSWORD_${upper name}"` is invisible to it, so this list is what the guard reads.
  # It is a *mirror*, not a second source: the assertion below compares it to `allSecrets` at build
  # time, so the two cannot drift silently in either direction, and a new repository that needs a
  # secret without being listed here fails `NixOS build` rather than passing CI and going unverified
  # on the host. Keep it sorted.
  declaredPasswordSecrets = [
    "RESTIC_PASSWORD_CONTINUITY"
    "RESTIC_PASSWORD_VAULT"
  ];

  # restic's own unit name, as the nixpkgs module spells it (it keys on the attrset name).
  unitFor = name: "restic-backups-dann-${name}";
in
{
  options.dann.backup = {
    enable = mkEnableOption ''
      off-host encrypted backups for this host — with append-only NOT enforced (a file-only target cannot
      refuse a rewrite; see the module header). Enabling it deploys two sops secrets,
      two timers and a target that must already exist — see the commissioning list at the top of
      `nixos/dann/backup.nix`
    '';

    sopsFile = mkOption {
      type = types.path;
      default = ./secrets/backup.yaml;
      description = ''
        The sops file holding every credential this module consumes. Both names are static
        configuration, so they live here and not in the `sudo-secretspec` vault.
      '';
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/dann-backup";
      description = ''
        Where the per-repository markers live (`<tag>.last`, `.exit`, `.manifest`, `.attempts`,
        `.verified`). Readable by `dann` over ssh so `fleet-watch dann` can alert on an overdue or
        failed backup; never contains a secret or a file's contents.
      '';
    };

    stateGroup = mkOption {
      type = types.str;
      default = "users";
      description = ''
        The group that owns the marker directory, i.e. the group the runtime user is in. On this host
        `users.users.dann` has no group of its own — `id dann` reads `gid=100(users)` — so a rule naming
        a group `dann` is a group that does not exist, and `systemd-tmpfiles` **skips the whole line**
        with `Failed to resolve group 'dann'`, leaving the directory uncreated. That is exactly what
        happened between arming and the first run on 2026-11-29: nothing failed loudly, the directory
        simply was not there, and `marker.sh`'s own `mkdir -p` would have created it `0755 root:root`
        instead — a permission change nothing would have reported. Derived from the user rather than
        hard-coded in the rule so the next host with a different primary group says so here.
      '';
    };

    stageRoot = mkOption {
      type = types.str;
      default = "/run/dann-backup-stage";
      description = "tmpfs root for the staged payload, one directory per repository.";
    };

    verify = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          The weekly restore drill. A successful push is not a verified restore, so this is on by
          default whenever the module is on; turning it off is a decision worth writing down.
        '';
      };
      onCalendar = mkOption {
        type = types.str;
        default = "Sun *-*-* 12:00:00";
        description = "When the drill runs. The serving side prunes Sundays 12:00 defeat-local; keep these apart.";
      };
      readDataSubset = mkOption {
        type = types.str;
        default = "5";
        description = "Percentage of pack data `restic check --read-data-subset` reads. The design fixed 5%.";
      };
    };

    retry = {
      maxAttempts = mkOption {
        type = types.int;
        default = 3;
        description = ''
          Attempts per UTC day for a failed backup. `Restart=on-failure` is refused for
          `Type=oneshot`, so retries come from `dann-backup-retry.timer` instead; the cap is what
          turns "the target is down" into a visible non-zero exit rather than a loop that hides it.
        '';
      };
      interval = mkOption {
        type = types.str;
        default = "20min";
        description = "How often the retry timer looks for failed jobs.";
      };
    };

    repositories = mkOption {
      description = ''
        One entry per off-host repository, keyed by tag. The two defaults are the Phase A scopes from
        `docs/off-host-backup/client-dann.md`; a second target (3-box future, or Phase B's independent
        cloud store) is an additional entry, not a change to this module.
      '';
      type = types.attrsOf (types.submodule ({ name, ... }: {
        options = {
          repository = mkOption {
            type = types.str;
            description = "Full restic repository URL. Never contains a credential — see `appendSecret`.";
          };
          tag = mkOption {
            type = types.str;
            default = name;
            description = "Tag written into every snapshot and used as the marker filename.";
          };
          passwordSecret = mkOption {
            type = types.str;
            default = "RESTIC_PASSWORD_${upper name}";
            description = "sops name of this repository's encryption password.";
          };
          appendSecret = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = ''
              sops name of the scoped HTTP credential, for a `rest:`-style remote. `null` — the default,
              and the interim `defeat` shape — means the repository is a path this host writes itself and
              no HTTP credential exists to leak.
            '';
          };
          restUsername = mkOption {
            type = types.str;
            default = "dann";
            description = ''
              The HTTP basic-auth username. Kept apart from the credential so a rotated password does
              not change the username, and so neither ever appears in the repository URL.
            '';
          };
          paths = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Live paths to back up directly, in addition to the staged payload.";
          };
          exclude = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = ''
              Exclusions applied to `paths`. The defaults below are §3 of the design: the sops age key,
              private keys, rendered `.env` files, token files and rebuildable caches must never enter
              a repository.
            '';
          };
          onCalendar = mkOption {
            type = types.str;
            description = "systemd calendar expression for this repository's daily run (host TZ is UTC).";
          };
          randomizedDelaySec = mkOption {
            type = types.str;
            default = "10min";
            description = "Jitter, so two entries never start in the same second.";
          };
          databases = mkOption {
            type = types.listOf (types.submodule {
              options = {
                source = mkOption { type = types.str; };
                name = mkOption { type = types.str; };
                optional = mkOption { type = types.bool; default = false; };
              };
            });
            default = [ ];
            description = "SQLite sources staged with `sqlite3 -readonly … .backup`, never copied live.";
          };
          files = mkOption {
            type = types.listOf (types.submodule {
              options = {
                source = mkOption { type = types.str; };
                name = mkOption { type = types.str; };
              };
            });
            default = [ ];
            description = "Single files staged as immutable copies (the drill reference among them).";
          };
          utf8 = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Staged names the weekly drill must find non-empty and valid UTF-8.";
          };
        };
      }));
      default = {
        continuity = {
          repository = "/var/backups/restic/dann-continuity";
          onCalendar = "*-*-* 04:00:00";
          # Entity continuity and non-secret host state. The staging directory is where the SQLite
          # copy and the immutable drill file land; the live paths are backed up in place.
          # 2026-12-31 coverage decision (Daniel's backup directive; lead Dann 14, correspondence-seat
          # snapshot audit): the original two paths covered only .local/state — the seat registry,
          # every seat's session transcripts, the entity inbox and the Hermes gateway state were
          # NOT in any snapshot. All four are non-Nix-recreatable entity state and belong here;
          # secret-bearing paths go to the vault scope below, not here.
          paths = [
            "/home/dann/.local/state/handoffs"
            "/home/dann/.local/state/bigteam"
            "/home/dann/.paseo"
            "/home/dann/.pi"
            "/var/lib/dann-web"
            "/var/lib/hermes"
          ];
          exclude = [
            "/var/lib/sops-nix/key.txt"
            "/home/dann/.local/share/opencode/auth.json"
            "/home/dann/.local/share/opencode/log"
            "/home/dann/.cache"
            "**/.ssh/**"
            "**/.env"
            "**/.env.*"
          ];
          databases = [
            # Optional on purpose, and the only optional one: an absent OpenCode database is a host
            # that has not run the host seat yet, not a broken backup. Its absence is recorded in the
            # manifest, so "no database was ever backed up" stays visible.
            { source = "/home/dann/.local/share/opencode/opencode.db"; name = "opencode.db"; optional = true; }
          ];
          files = [
            # An immutable copy of the one file whose loss would be unrecoverable, so a concurrent
            # handoff edit cannot change the bytes that are hashed and drilled.
            {
              source = "/home/dann/.local/state/handoffs/chains/standalone-a276/SESSION_LOG.md";
              name = "SESSION_LOG.md";
            }
          ];
          utf8 = [ "SESSION_LOG.md" ];
        };

        vault = {
          repository = "/var/backups/restic/dann-vault";
          onCalendar = "*-*-* 05:00:00";
          # Runtime-mutable credentials and the hash-chained audit ledger. Staged paths only: nothing
          # here is read live, and the vault directory itself is 0700 sudo-secretspec.
          # 2026-12-31: the secret-bearing state joins the vault scope so the continuity/vault
          # blast-radius split stays honest — provider-key envs (by name in ~/.config), the gh token,
          # and the dann-web deploy/read/inbox SSH keys ride ONLY in the vault repo with its own
          # password, never in the continuity copy the daily pull takes first.
          paths = [
            "/home/dann/.config"
            "/home/dann/.ssh"
          ];
          databases = [
            { source = "/var/lib/sudo-secretspec/secrets.db"; name = "secrets.db"; }
            { source = "/var/lib/sudo-secretspec/broker-audit.sqlite3"; name = "broker-audit.sqlite3"; }
            { source = "/var/lib/sudo-secretspec/broker-history.sqlite3"; name = "broker-history.sqlite3"; }
          ];
          files = [
            # A private copy of the declaration manifest: it is configuration, not a secret, and the
            # declaration half of a restore is useless without it.
            { source = "/var/lib/sudo-secretspec/secretspec.toml"; name = "secretspec.toml"; }
          ];
          exclude = [
            # .config can pick up cache-like trees; nothing under them is configuration.
            "**/.cache/**"
          ];
        };
      };
    };
  };

  config = mkIf cfg.enable (lib.mkMerge [
    # ── credentials: declared here, owned by this module ─────────────────────────────────────────
    {
      # The literal list above is a mirror of the derived names, and a guard reads it as text. If a
      # repository is added, renamed (`passwordSecret` override included) or removed, this assertion
      # is what stops the mirror and the derivation drifting apart.
      assertions = [
        {
          assertion = lib.sort (a: b: a < b) allSecrets == lib.sort (a: b: a < b) declaredPasswordSecrets;
          message = ''
            dann.backup: the derived sops names and `declaredPasswordSecrets` disagree.
            derived: ${lib.concatStringsSep ", " allSecrets}
            literal: ${lib.concatStringsSep ", " declaredPasswordSecrets}
            The literal is what .github/workflows/secrets-drift.yml reads; update it in the same
            commit as the repository change, and add the same names to sops_report() in
            nixos/dann/verify-pools.sh with EXPECTED_BASE_CHECKS bumped to match.
          '';
        }
      ];

      sops.secrets = lib.genAttrs allSecrets (_: {
        sopsFile = cfg.sopsFile;
        owner = "root";
        group = "root";
        mode = "0400";
      });

      # The HTTP credential is the one secret restic wants in its *environment*; a template gives it
      # one at activation, which is the only point where systemd's load order is on our side.
      sops.templates = lib.mapAttrs' (name: repo: lib.nameValuePair "dann-backup-${name}.env" {
        owner = "root";
        group = "root";
        mode = "0400";
        content = ''
          RESTIC_REST_USERNAME=${repo.restUsername}
          RESTIC_REST_PASSWORD=${config.sops.placeholder."${repo.appendSecret}"}
        '';
      }) httpRepos;

      systemd.tmpfiles.rules = [
        # 0750 root:<stateGroup> — the markers are the operator's only view from outside, and they
        # hold no secret: timestamps, exit codes and SHA-256 hashes only. The group must EXIST: a
        # tmpfiles line naming a missing group is skipped whole, silently (see `stateGroup`).
        "d ${cfg.stateDir} 0750 root ${cfg.stateGroup} -"
        # restic creates its repository directory 0700; the pull on `defeat` reads it as `dann`, so the
        # parent is created here and the repository is re-permissioned after every run (see below).
        "d /var/backups/restic 0755 root root -"
      ];
    }

    # ── one restic job per repository, everything derived from the entry ─────────────────────────
    {
      services.restic.backups = lib.mapAttrs' (name: repo: lib.nameValuePair "dann-${name}" {
      repository = repo.repository;
      passwordFile = config.sops.secrets."${repo.passwordSecret}".path;
      environmentFile = lib.mkIf (repo.appendSecret != null) config.sops.templates."dann-backup-${name}.env".path;

      # Initialised off-host only, pruned off-host only. Both are the append-only invariant; neither
      # is a default that can be flipped without breaking it.
      initialize = false;
      pruneOpts = [ ];

      paths = [ (stagePath name) ] ++ repo.paths;
      exclude = repo.exclude;
      extraBackupArgs = [
        "--one-file-system"
        "--tag=${repo.tag}"
        # `--group-by host,tags` keeps identical-looking snapshots from two future targets in
        # separate retention groups on the serving side.
        "--group-by=host,tags"
      ];
      # System CA validation against the target's certificate; no `-o insecure-*` anywhere.
      extraOptions = [ ];

      timerConfig = {
        OnCalendar = repo.onCalendar;
        RandomizedDelaySec = repo.randomizedDelaySec;
        Persistent = true;
      };

      backupPrepareCommand = ''
        ${markerScript}/bin/dann-backup-marker start ${lib.escapeShellArg cfg.stateDir} \
          ${lib.escapeShellArg repo.tag} ${specFile repo}
        ${stageScript}/bin/dann-backup-stage ${lib.escapeShellArg (stagePath name)} ${specFile repo}
      '';

      # `ExecStopPost`, so it runs on success, failure and interruption alike: the manifest that the
      # weekly drill compares against is published only when restic itself said the run was good, and
      # the plaintext stage is removed on every path out.
      backupCleanupCommand = ''
        ${markerScript}/bin/dann-backup-marker finish ${lib.escapeShellArg cfg.stateDir} \
          ${lib.escapeShellArg repo.tag} "''${EXIT_STATUS:-1}"
        ${pkgs.coreutils}/bin/rm -rf ${lib.escapeShellArg (stagePath name)}
      '' + lib.optionalString (lib.hasPrefix "/" repo.repository) ''
        # Ciphertext, and somebody else's job to read: restic writes its repository 0700/0600, and the
        # pull on `defeat` runs as `dann`. `|| true` because a permission fix must never turn a good
        # backup into a failed unit — the pull reports its own failure.
        ${pkgs.coreutils}/bin/chmod -R go+rX ${lib.escapeShellArg repo.repository} 2>/dev/null || true
      '';
      }) cfg.repositories;
    }

    {
      # The marker script needs to know where the stage is; it is passed by environment so the
      # cleanup hook above can copy the manifest out before the stage is deleted.
      #
      # ── bounded retry: the mechanism systemd cannot give us for Type=oneshot ──────────────────
      systemd.services = lib.mkMerge [
        (lib.mapAttrs' (name: repo: lib.nameValuePair "restic-backups-dann-${name}" {
          # `backupPrepareCommand` posts the start marker and stages; the only thing added here is where
          # the cleanup hook finds the manifest, and a start limit that cannot masquerade as the alarm
          # (retries are capped by `dann.backup.retry.maxAttempts`, not by systemd).
          environment.DANN_BACKUP_STAGE = stagePath name;
          unitConfig.StartLimitIntervalSec = 0;
          unitConfig.StartLimitBurst = 0;
        }) cfg.repositories)

        {
          dann-backup-retry = {
            description = "Dann: bounded retry of failed off-host copies (append-only NOT enforced)";
            wants = [ "network-online.target" ];
            after = [ "network-online.target" ];
            serviceConfig = {
              Type = "oneshot";
              # The retry is a supervisor, not a backup: it may start units, and it holds no credential.
            };
            script = ''
              exec ${retryScript}/bin/dann-backup-retry ${lib.escapeShellArg cfg.stateDir} ${toString cfg.retry.maxAttempts} \
              ${lib.concatStringsSep " " (lib.mapAttrsToList (name: repo:
                "${lib.escapeShellArg (unitFor name)} ${lib.escapeShellArg repo.tag}"
              ) cfg.repositories)}
            '';
          };

          # ── weekly "a push is not a restore" drill ───────────────────────────────────────────
          dann-backup-verify = mkIf cfg.verify.enable {
            description = "Dann: weekly restore drill for the off-host copies (append-only NOT enforced)";
            wants = [ "network-online.target" ];
            after = [ "network-online.target" ];
            serviceConfig = {
              Type = "oneshot";
              # Restores into a root-only tmpfs tree and deletes it on every exit path.
              PrivateTmp = true;
            };
            script = ''
              rc=0
              ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: repo: ''
                ${verifyScript}/bin/dann-backup-verify \
                  --tag ${lib.escapeShellArg repo.tag} \
                  --repository ${lib.escapeShellArg repo.repository} \
                  --password-file ${config.sops.secrets."${repo.passwordSecret}".path} \
                  --env-file ${lib.escapeShellArg (if repo.appendSecret != null then config.sops.templates."dann-backup-${name}.env".path else "")} \
                  --state-dir ${lib.escapeShellArg cfg.stateDir} \
                  --stage-path ${lib.escapeShellArg (stagePath name)} \
                  --spec ${specFile repo} \
                  --subset ${lib.escapeShellArg cfg.verify.readDataSubset} \
                  --tmp-root /run || rc=1
              '') cfg.repositories)}
              exit $rc
            '';
          };
        }
      ];

      systemd.timers.dann-backup-retry = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "10min";
          OnUnitActiveSec = cfg.retry.interval;
          Persistent = false; # a retry that fires at boot for yesterday's window is noise
        };
      };

      systemd.timers.dann-backup-verify = mkIf cfg.verify.enable {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.verify.onCalendar;
          RandomizedDelaySec = "30min";
          Persistent = true;
        };
      };
    }
  ]);
}
