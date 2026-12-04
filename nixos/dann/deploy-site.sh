#!/bin/sh
# dann-web-deploy — the ONLY thing the publishing key can do: replace the site's files from a tar stream on stdin.
#
# Why a forced command rather than a shell: the machine that authors the site is not the machine that serves it,
# and the authoring host needs exactly one capability — "put these files where the site is served from". An
# ordinary key would grant a shell on the host that fronts the tailnet; this grants a directory replacement and
# cannot read, write or execute anything else. See the authorised-keys entry in configuration.nix.
#
# Contract:
#   in   a gzip'd tar stream of the built site, whose root contains index.html
#   out  the site directory replaced atomically, the server restarted, a one-line summary on stdout
#
# Refusals are deliberate: a payload without index.html is not a site (a bad `tar` call or an empty directory),
# and serving it would replace a working site with a 404 farm.
set -eu

site=/var/lib/dann-web/site
unit=dann-web.service

staging=$(mktemp -d "${site}.new.XXXXXX") || { echo "deploy: cannot create a staging directory" >&2; exit 1; }
trap 'rm -rf "$staging"' EXIT INT TERM

tar -xzf - -C "$staging" --no-same-owner --no-same-permissions || {
  echo "deploy: payload is not a readable tar stream" >&2; exit 1; }

if [ ! -f "$staging/index.html" ]; then
  echo "deploy: refusing — no index.html at the payload root (not a site)" >&2
  exit 1
fi

# The server reads as a DynamicUser: world-readable files, directories traversable, nothing executable.
chmod -R u=rwX,go=rX "$staging"

old="${site}.old.$$"
mv "$site" "$old" || { echo "deploy: cannot move the current site aside" >&2; exit 1; }
mv "$staging" "$site" || { echo "deploy: cannot install the new site; restoring" >&2; mv "$old" "$site"; exit 1; }
trap - EXIT INT TERM
rm -rf "$old"

# darkhttpd chdirs to the site root at startup, so it is holding the *old* directory inode: without this restart
# it would keep serving the previous site while the new one sat untouched beside it. `dann` is wheel with
# NOPASSWD, which is this host's accepted shape (configuration.nix says so plainly rather than implying a
# boundary that does not exist).
sudo -n systemctl restart "$unit" || { echo "deploy: files installed but $unit did not restart" >&2; exit 1; }

echo "deploy: site replaced ($(find "$site" -name index.html | wc -l | tr -d ' ') pages), $unit restarted"
