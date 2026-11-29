#!/usr/bin/env bash
# retry.sh — bounded retry for the backup units, because systemd will not restart a Type=oneshot.
#
# `Restart=on-failure` is refused for `Type=oneshot` ("Service has Restart= setting other than no,
# which isn't allowed for Type=oneshot services"), so the restic module's own unit cannot retry a
# transient network failure by itself. This timer is the retry: every `interval` it looks at each
# job's published `<tag>.exit` and starts the unit again while
#   * the last run failed,
#   * the unit is not already running,
#   * and fewer than `max` attempts have been made today.
#
# The daily cap is per *calendar day in UTC* and is reset by a new `<tag>.attempts` date, so a target
# that is down all day costs `max` attempts and then goes quiet with a visible non-zero exit — the
# operator is paged by an overdue `*.last`, not by a retry loop that never ends.
#
# Usage: retry.sh <state-dir> <max-attempts> <unit> <tag> [<unit> <tag> ...]
set -uo pipefail

state=${1:?usage: retry.sh STATE_DIR MAX UNIT TAG [UNIT TAG ...]}
max=${2:?}
shift 2

today=$(date -u +%Y-%m-%d)
rc=0

while [ "$#" -ge 2 ]; do
  unit=$1 tag=$2
  shift 2

  exit_file="$state/$tag.exit"
  attempts_file="$state/$tag.attempts"

  last_rc=0
  [ -r "$exit_file" ] && last_rc=$(cat "$exit_file" 2>/dev/null || echo 0)
  if [ "$last_rc" = 0 ]; then
    continue
  fi

  if systemctl is-active --quiet "$unit"; then
    continue
  fi

  attempts=0
  day=""
  if [ -r "$attempts_file" ]; then
    day=$(cut -d' ' -f1 "$attempts_file" 2>/dev/null || true)
    attempts=$(cut -d' ' -f2 "$attempts_file" 2>/dev/null || echo 0)
  fi
  [ "$day" = "$today" ] || attempts=0

  if [ "$attempts" -ge "$max" ]; then
    echo "retry: $tag gave up today after $attempts attempts (exit=$last_rc)" >&2
    continue
  fi

  attempts=$((attempts + 1))
  printf '%s %s' "$today" "$attempts" >"$attempts_file"
  echo "retry: starting $unit (attempt $attempts/$max today, previous exit=$last_rc)" >&2
  if ! systemctl start "$unit"; then
    echo "retry: systemctl start $unit failed" >&2
    rc=1
  fi
done

exit "$rc"
