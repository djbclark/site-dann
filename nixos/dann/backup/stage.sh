#!/usr/bin/env bash
# stage.sh — materialise one backup job's staged payload into a fresh private directory.
#
# Called by systemd's `backupPrepareCommand` for every `services.restic.backups.<name>` entry this
# module generates, with the staged directory as $1 and a spec file as $2.
#
# Contract, in the order it matters:
#   * The directory is created fresh (root:root, 0700) and emptied first, so a previous failed run
#     can never contribute a stale file to this snapshot.
#   * A **required** source that is missing fails the run. An **optional** one is recorded as
#     absent in the manifest and skipped — never silently treated as an empty file.
#   * Every staged file gets a SHA-256 in `manifest`, which travels *inside* the snapshot. The job
#     copies that manifest out to the state directory after a successful run, so the weekly drill
#     can compare a restored file against the hash recorded at backup time rather than against the
#     snapshot's own copy of the hash (a corrupted snapshot that corrupts both would otherwise
#     verify clean — the trap this exists to avoid).
#   * A live SQLite database is never copied with a plain read: `sqlite3 -readonly .backup` takes a
#     consistent online snapshot in WAL mode. `timeout` bounds a wedged writer.
#
# Spec file grammar, one record per line, '#' comments allowed:
#     db   <absolute source>  <name in stage>  required|optional
#     file <absolute source>  <name in stage>  required|optional
#     utf8 <name in stage>                              # must be restored non-empty UTF-8 later
#
# Exit 0: the stage is complete and `manifest` lists every file with its hash.
# Exit 1: a required source failed or is missing — the run must not proceed to restic.
set -euo pipefail

stage=${1:?usage: stage.sh STAGE_DIR SPEC_FILE}
spec=${2:?usage: stage.sh STAGE_DIR SPEC_FILE}

umask 077
rm -rf "$stage"
mkdir -p "$stage"
chmod 0700 "$stage"

manifest="$stage/manifest"
{
  printf '# dann backup stage manifest\n'
  printf 'created_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'host=%s\n' "$(uname -n)"
  printf 'stage=%s\n' "$stage"
} >"$manifest"

records=0
while read -r kind src name req; do
  case "$kind" in
    ''|'#'*) continue ;;
  esac
  case "$kind" in
    utf8)
      # Declaration only: the drill reads this list back from the manifest.
      printf 'utf8 %s\n' "$src" >>"$manifest"
      continue
      ;;
    db|file) ;;
    *)
      echo "stage: unknown record kind '$kind' in $spec" >&2
      exit 1
      ;;
  esac

  if [ ! -e "$src" ]; then
    if [ "$req" = optional ]; then
      printf 'absent %s\n' "$name" >>"$manifest"
      echo "stage: optional source absent, recorded: $src" >&2
      continue
    fi
    echo "stage: REQUIRED source missing: $src" >&2
    exit 1
  fi

  if [ "$kind" = db ]; then
    # -readonly opens the file read-only; .backup then writes a consistent copy elsewhere.
    if ! timeout 120 sqlite3 -readonly "$src" ".timeout 5000" ".backup '$stage/$name'"; then
      echo "stage: sqlite .backup failed for $src" >&2
      exit 1
    fi
    # An integrity check on the *copy* is cheap next to a backup window and catches a source that
    # was already damaged before it was staged.
    if ! timeout 120 sqlite3 -readonly "$stage/$name" 'PRAGMA integrity_check;' | grep -qx ok; then
      echo "stage: staged copy of $name fails integrity_check" >&2
      exit 1
    fi
  else
    # `install` with mode 0400, not `cp`: an immutable copy for the drill file, so a concurrent
    # handoff edit cannot change the bytes we are about to hash.
    install -m 0400 -- "$src" "$stage/$name"
  fi

  sum=$(sha256sum -- "$stage/$name" | cut -d' ' -f1)
  printf 'sha256 %s %s\n' "$sum" "$name" >>"$manifest"
  records=$((records + 1))
done <"$spec"

if [ "$records" -eq 0 ]; then
  echo "stage: spec $spec produced no records — refusing an empty snapshot" >&2
  exit 1
fi

sync
echo "stage: ok records=$records stage=$stage"
