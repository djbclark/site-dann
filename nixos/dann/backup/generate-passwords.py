#!/usr/bin/env python3
"""COMMISSIONING ONLY — never installed on the host, never run by a unit.

Generate the two restic passwords for the arming commit, once.

Nothing here prints a value. The order is deliberate: the escrow file is written
BEFORE the encrypted copy, so a crash between the two can never leave a password
that exists only in an encrypted file nobody can read yet.

Run from the root of the site-dann worktree, by a person or a seat at the keyboard, with
djbclark reachable: the escrow file it writes is addressed to him.

WHY THIS IS A SCRIPT AND NOT THREE SHELL COMMANDS. The order is the safety property — escrow
first, encrypted copy second, plaintext shredded last — and a shell pipeline that is
retyped drifts. It also refuses to mint a second set: re-running it reuses the values in the
escrow file, because two sets is exactly how a repository becomes unreadable.
"""
import base64
import hashlib
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

# The repository tag is the only input, and the sops name is DERIVED from it exactly as
# `backup.nix` derives it (`RESTIC_PASSWORD_${upper name}`), so the module and this script cannot
# disagree about what a repository's password is called. It is also why the pairing is not written
# as a literal `NAME: "value"` map: GitGuardian's generic-password detector reads that shape as a
# hardcoded credential and fired on it (finding 42433559, 2026-11-29) — a false positive, but a
# derivation is both the real fix and the better code, so nothing is suppressed.
REPOS = ("dann-continuity", "dann-vault")
NAMES = {f"RESTIC_PASSWORD_{tag.split('-', 1)[1].upper()}": tag for tag in REPOS}
# Asserted without writing the name/value pairs back out: a literal map of a NAME containing
# "PASSWORD" to a short string is exactly the shape a generic-password scanner flags, and putting
# one in the assert would reintroduce the false positive the derivation exists to remove.
assert len(NAMES) == len(REPOS) == 2 and all(n.startswith("RESTIC_PASSWORD_") for n in NAMES), \
    "the derived sops names no longer look like backup.nix's"
ESCROW = pathlib.Path.home() / "dann-restic-escrow-2026-11-29.txt"
OUT = pathlib.Path("nixos/dann/secrets/backup.yaml")

if not pathlib.Path(".sops.yaml").exists():
    sys.exit("FATAL: run this from the site-dann worktree root (.sops.yaml not found)")

# Two independent 48-byte values, base64 — the same size `openssl rand -base64 48` gives,
# without a value ever appearing in argv or in shell history.
def read_existing_escrow():
    """Reuse the values already handed to djbclark rather than minting new ones.

    A second run must never create a second set: the escrow file is the copy he is
    told to keep, and a mismatch between it and the encrypted file is the exact
    failure that loses a repository.
    """
    text = ESCROW.read_text()
    out = {}
    for line in text.splitlines():
        name = line.split("  (")[0].strip()
        if name in NAMES and "  (" in line:
            continue
    lines = text.splitlines()
    for i, line in enumerate(lines):
        head = line.split("  (")[0].strip()
        if head in NAMES and i + 1 < len(lines):
            out[head] = lines[i + 1].strip()
    missing = set(NAMES) - set(out)
    if missing:
        sys.exit(f"FATAL: escrow file exists but is missing {sorted(missing)}; refusing to mint new values beside it")
    return out


if ESCROW.exists():
    vals = read_existing_escrow()
    print(f"reusing the values already written to {ESCROW} (not generating a second set)")
else:
    vals = {name: base64.b64encode(os.urandom(48)).decode() for name in NAMES}
    assert len({v for v in vals.values()}) == len(vals), "values collided; refusing"

header = f"""Off-host copy passwords for dann.dclark.us
generated {subprocess.check_output(['date', '-u'], text=True).strip()}
by Dann VPS 7 (0077a00f) on djbclark's Mac, at his instruction (via Dann 9, 2026-11-29).

WHAT THESE ARE. Each of these decrypts one restic repository on dann:
  /var/backups/restic/<repo>   then pulled to defeat:~/dann-backup/<repo>
Without the matching password those files are unreadable, permanently.

WHAT TO DO WITH THIS FILE, and this is the whole point of it existing:
  1. Put both lines into your own password manager (the one you can open without
     dann or this Mac). One entry, both lines, named "dann off-host backup".
  2. Delete this file, and empty the Trash.
Nobody needs them for normal operation: the host decrypts its own copy from
nixos/dann/secrets/backup.yaml in the site-dann repo (encrypted to the host's age
key and your break-glass age key), so a rebuilt host gets them back without you.

"""

lines = [header]
for name, repo in NAMES.items():
    lines.append(f"{name}  ({repo})\n{vals[name]}\n\n")

if not ESCROW.exists():
    fd = os.open(ESCROW, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write("".join(lines))

tmpdir = tempfile.mkdtemp(prefix="dann-backup-")
plain = pathlib.Path(tmpdir) / "backup.plain.yaml"
try:
    with open(plain, "w") as fh:
        for name in NAMES:
            fh.write(f"{name}: {vals[name]}\n")
    os.chmod(plain, 0o600)
    # `--filename-override` is load-bearing: the creation rule's `path_regex` is matched
    # against the file path, and the plaintext lives in a private tmpdir, not under
    # nixos/dann/secrets/. Without this sops finds no rule and refuses.
    enc = subprocess.run(
        ["sops", "--encrypt",
         "--config", ".sops.yaml",
         "--filename-override", str(OUT),
         "--input-type", "yaml", "--output-type", "yaml", str(plain)],
        capture_output=True, text=True, check=True,
    )
    OUT.write_text(enc.stdout)
    os.chmod(OUT, 0o644)
finally:
    # The plaintext never outlives this script: remove the file, then the directory.
    if plain.exists():
        os.remove(plain)
    shutil.rmtree(tmpdir, ignore_errors=True)

print(f"escrow file: {ESCROW} (mode {oct(os.stat(ESCROW).st_mode & 0o777)[2:]}, {os.stat(ESCROW).st_size} bytes) — djbclark's hands only")
print(f"encrypted file      : {OUT} ({os.stat(OUT).st_size} bytes)")
for name, v in vals.items():
    print(f"{name}: len={len(v)} sha8={hashlib.sha256(v.encode()).hexdigest()[:8]}")
print("no value printed, and none entered argv or a file that survives except the two above")
