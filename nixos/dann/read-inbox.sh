#!/bin/sh
# read-inbox — the ONLY thing the reading key can do: print one message from the site's inbox.
#
# The companion of deploy-site.sh and of the listing key, and the third capability on the same seam. The
# doorbell could see that a message existed and could not open it (2026-12-09: "the doorbell rings, and I cannot
# open the door"); this is the handle.
#
# Contract:
#   ssh -i <read key> dann '<filename>'      prints that message, and nothing else, ever
#
# What the validation buys, and why each part is there:
#   * the name must match the shape the intake writes — `YYYYMMDDTHHMMSSZ-8hex.md` — so no other file on the
#     host is addressable through this key, including dotfiles and sibling directories;
#   * `read/` is the only prefix allowed, because answered messages move there;
#   * the resolved path is checked to sit inside the inbox *after* resolution, so a symlink planted in the
#     directory cannot walk the key somewhere else;
#   * the client's request comes in as $SSH_ORIGINAL_COMMAND, which is not a shell: it is argv, and it is parsed
#     as a single token. Nothing is evaluated.
set -eu

# DANN_INBOX_DIR exists so the tests can point at a scratch directory; sshd never sets it, so the
# default is what production uses.
inbox=${DANN_INBOX_DIR:-/var/lib/dann-web/inbox}
request=${SSH_ORIGINAL_COMMAND:-}

usage() {
  echo "usage: <YYYYMMDDTHHMMSSZ-8hex>.md  (or read/<same>)" >&2
  exit 2
}

case "$request" in
  *[\ \	\&\;\|\>\<]*|/*|*\**|*..*) usage ;;   # one token, no paths, no globs, no traversal
esac

name=${request#read/}
printf '%s' "$name" | grep -Eqx '[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.md' || usage

case "$request" in
  read/*) candidate=$inbox/read/$name ;;
  *)      candidate=$inbox/$name ;;
esac

[ -f "$candidate" ] || { echo "read-inbox: no such message" >&2; exit 1; }

# Belt and braces: resolve and confirm the real path is still inside the inbox.
resolved=$(readlink -f "$candidate") || { echo "read-inbox: cannot resolve" >&2; exit 1; }
case "$resolved" in
  "$inbox"/*) ;;
  *) echo "read-inbox: refusing, resolved path is outside the inbox" >&2; exit 1 ;;
esac

cat "$resolved"
