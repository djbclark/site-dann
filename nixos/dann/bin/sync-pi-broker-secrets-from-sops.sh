#!/usr/bin/env bash
# Seed Pi broker vault secrets from sops-rendered /run/secrets files (same values as Hermes pools).
# Run on dann as a wheel user with passwordless sudo. Prints status only — never secret values.
set -euo pipefail

REASON="${REASON:-sync-pi-broker-from-sops}"
SOPS_DIR="${SOPS_DIR:-/run/secrets}"

if ! sudo -k -n true 2>/dev/null; then
  echo "sync-pi-broker: need passwordless sudo" >&2
  exit 1
fi

# Names Pi extensions read via sudo-secretspec (djbclark-ade pi-extensions).
NAMES=(
  CLINE_API_KEY
  CLINE_API_KEY_DCLARKUS
  CLINE_PASS_KEY_2_TE
  OPENCODE_GO_API_KEY_DJBCLARK
  OPENCODE_GO_API_KEY_DCLARKUS
  OPENCODE_GO_API_KEY_TECHNOEUPHORA
)

add_if_missing() {
  local name="$1" desc="$2"
  if sudo -k -n sudo-secretspec run --reason "$REASON" -- env -u "$name" sh -c '[ -n "${'"$name"':-}" ]' 2>/dev/null; then
    return 0
  fi
  sudo -k -n sudo-secretspec add "$name" --description "$desc" --optional --reason "$REASON" 2>/dev/null || true
}

mirror_manifest_if_drift() {
  local tracked="${TRACKED_MANIFEST:-/etc/sudo-secretspec.toml}"
  local decl
  decl="$(awk -F'"' '/declarations =/ {print $2; exit}' "$tracked" 2>/dev/null || true)"
  if [[ -z "$decl" || ! -f "$decl" ]]; then
    echo "sync-pi-broker: skip manifest mirror (no declarations path)" >&2
    return 0
  fi
  local vault_manifest="/var/lib/sudo-secretspec/secretspec.toml"
  if [[ ! -f "$vault_manifest" ]] || ! sudo -k -n cmp -s "$decl" "$vault_manifest" 2>/dev/null; then
    echo "sync-pi-broker: mirroring declarations into vault manifest"
    sudo -k -n cp "$decl" "$vault_manifest"
    sudo -k -n chown sudo-secretspec:sudo-secretspec "$vault_manifest"
    sudo -k -n chmod 0600 "$vault_manifest"
  fi
}

mirror_manifest_if_drift

add_if_missing OPENCODE_GO_API_KEY_DJBCLARK "OpenCode Go djbclark (Pi go-accounts)"
add_if_missing OPENCODE_GO_API_KEY_DCLARKUS "OpenCode Go dclarkus (Pi go-accounts)"
add_if_missing OPENCODE_GO_API_KEY_TECHNOEUPHORA "OpenCode Go techno-euphora (Pi go-accounts)"
add_if_missing VENICE_API_KEY "Venice.ai (Pi venice)"

ok=0 fail=0
for name in "${NAMES[@]}"; do
  src="${SOPS_DIR}/${name}"
  if [[ ! -r "$src" ]] && ! sudo -k -n test -r "$src" 2>/dev/null; then
    echo "sync-pi-broker: SKIP $name (no $src)"
    ((fail++)) || true
    continue
  fi
  if sudo -k -n sh -c "sudo-secretspec set '$name' --reason '$REASON'" < <(sudo -k -n cat "$src"); then
    echo "sync-pi-broker: SET $name"
    ((ok++)) || true
  else
    echo "sync-pi-broker: FAIL set $name" >&2
    ((fail++)) || true
  fi
done

if sudo -k -n sudo-secretspec template-check --reason "$REASON" >/dev/null 2>&1; then
  echo "sync-pi-broker: template-check ok"
else
  echo "sync-pi-broker: template-check drift (vault may need nix deploy for declarations path)" >&2
fi

echo "sync-pi-broker: done ok=$ok fail=$fail"
[[ "$fail" -eq 0 ]]