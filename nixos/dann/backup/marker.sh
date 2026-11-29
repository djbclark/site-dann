#!/usr/bin/env bash
# marker.sh — publish one backup job's outcome where an off-host watcher can read it.
#
#   marker.sh start  <state-dir> <tag> <spec>          # before restic runs
#   marker.sh finish <state-dir> <tag> <exit-status>   # always, as ExecStopPost
#
# Why a marker and not "the unit failed": `dann` runs no messaging platform, so the only channel the
# operator has is a file on the host that `fleet-watch dann` reads over ssh. A unit that fails
# silently and a host that has not been backed up since Tuesday look identical from outside; a
# `*.last` / `*.exit` pair makes them different. Written `*.new` then `mv -f`, so a reader never
# sees half a line (the tier1-mirror / pool-verify pattern).
#
# It never fails the unit: a marker that cannot be written is reported and the backup's own status
# stands, because a failed marker must not turn a good backup into a red unit.
set -uo pipefail

mode=${1:?usage: marker.sh start|finish ...}

write_atomic() { # path, content
  local path=$1 content=$2 tmp="$1.new"
  printf '%s' "$content" >"$tmp" 2>/dev/null && mv -f "$tmp" "$path" 2>/dev/null
}

case "$mode" in
  start)
    state=${2:?}; tag=${3:?}; spec=${4:-}
    mkdir -p "$state" 2>/dev/null
    write_atomic "$state/$tag.started" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # A previous success marker stays visible until this run replaces it: "last known good" is the
    # number the watcher alerts on, and blanking it at every attempt would hide a stale backup.
    [ -n "$spec" ] && cp -f -- "$spec" "$state/$tag.spec" 2>/dev/null
    ;;
  finish)
    state=${2:?}; tag=${3:?}; rc=${4:?}
    stage=${DANN_BACKUP_STAGE:-}
    mkdir -p "$state" 2>/dev/null
    if [ "$rc" = 0 ]; then
      write_atomic "$state/$tag.last" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      # The manifest the snapshot was built from, kept OUTSIDE the snapshot: the weekly drill
      # compares a restored file against these hashes, not against the hashes the snapshot carries.
      if [ -n "$stage" ] && [ -r "$stage/manifest" ]; then
        cp -f -- "$stage/manifest" "$state/$tag.manifest.new" 2>/dev/null &&
          mv -f -- "$state/$tag.manifest.new" "$state/$tag.manifest" 2>/dev/null
      fi
    fi
    write_atomic "$state/$tag.exit" "$rc"
    ;;
  *)
    echo "marker: unknown mode '$mode'" >&2
    exit 2
    ;;
esac
exit 0
