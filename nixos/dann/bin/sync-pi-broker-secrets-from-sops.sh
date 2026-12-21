#!/usr/bin/env bash
# Seed Pi broker vault secrets from sops-rendered /run/secrets files (same values as Hermes pools).
# Run on dann as a wheel user with passwordless sudo. Prints status only — never secret values.
#
# Usage: sync-pi-broker-secrets-from-sops.sh [--force]
#   Default (--no-overwrite): skips keys that are already non-empty in the vault.
#   --force: overwrites existing vault values from /run/secrets (still strips NAME= prefix).
set -euo pipefail

FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --no-overwrite) FORCE=0 ;;
    -h|--help)
      echo "Usage: $0 [--force | --no-overwrite]"
      exit 0
      ;;
    *)
      echo "sync-pi-broker: unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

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

is_set_in_vault() {
  local name="$1"
  sudo -k -n sudo-secretspec run --reason "$REASON" -- env -u "$name" sh -c '[ -n "${'"$name"':-}" ]' 2>/dev/null
}

add_if_missing() {
  local name="$1" desc="$2"
  if is_set_in_vault "$name"; then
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

# Read a sops systemd EnvironmentFile (/run/secrets/<NAME> containing NAME=VALUE or bare VALUE)
# and emit the bare value without trailing newline or surrounding matching quotes. Never logs values.
extract_sops_value() {
  local name="$1" src="$2"
  sudo -k -n python3 -c '
import pathlib, sys
name, src = sys.argv[1], sys.argv[2]
raw = pathlib.Path(src).read_text("utf-8").strip()
prefix = f"{name}="
val = raw[len(prefix):] if raw.startswith(prefix) else raw
if len(val) >= 2 and val[0] == val[-1] and val[0] in ("\"", "\x27"):
    val = val[1:-1]
if not val:
    sys.exit(1)
sys.stdout.write(val)
' "$name" "$src"
}

mirror_manifest_if_drift

add_if_missing OPENCODE_GO_API_KEY_DJBCLARK "OpenCode Go djbclark (Pi go-accounts)"
add_if_missing OPENCODE_GO_API_KEY_DCLARKUS "OpenCode Go dclarkus (Pi go-accounts)"
add_if_missing OPENCODE_GO_API_KEY_TECHNOEUPHORA "OpenCode Go techno-euphora (Pi go-accounts)"
add_if_missing VENICE_API_KEY "Venice.ai (Pi venice)"

ok=0 skipped=0 fail=0
for name in "${NAMES[@]}"; do
  src="${SOPS_DIR}/${name}"
  if [[ "$FORCE" -eq 0 ]] && is_set_in_vault "$name"; then
    echo "sync-pi-broker: KEEP $name (already set; pass --force to overwrite)"
    ((skipped++)) || true
    continue
  fi
  if [[ ! -r "$src" ]] && ! sudo -k -n test -r "$src" 2>/dev/null; then
    echo "sync-pi-broker: SKIP $name (no $src)"
    ((fail++)) || true
    continue
  fi
  if extract_sops_value "$name" "$src" | sudo -k -n sudo-secretspec set "$name" --reason "$REASON"; then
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

echo "sync-pi-broker: done ok=$ok skipped=$skipped fail=$fail"
[[ "$fail" -eq 0 ]]
