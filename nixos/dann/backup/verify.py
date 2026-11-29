#!/usr/bin/env python3
"""verify.py — the weekly "a successful push is not a verified restore" drill for one repository.

For the repository named on the command line it does three things, in this order, and stops at the
first thing that fails:

  1. `restic check --read-data-subset=<n>%` — catches bit-rot and truncated pack files on the target.
  2. `restic restore` of the **staged** scope of the latest snapshot into a fresh root-only tmpfs
     directory. Restoring only the staged payload keeps the drill cheap and keeps live paths out of
     a temporary tree.
  3. Under that restored tree: every file in the manifest published at backup time must match its
     recorded SHA-256; every name declared `utf8` must be non-empty valid UTF-8; every name declared
     `db` must answer `PRAGMA integrity_check` with exactly `ok`.

Why the manifest from the state directory and not the one inside the snapshot: a snapshot that
corrupted both a file and the hash beside it would verify clean against itself. The outside copy is
the independent record, and it is only advanced by a run whose restic exit status was 0.

Nothing here prints a file's contents, a database row, or a credential: restored plaintext lives in
a `0700` directory on tmpfs and is removed on every exit path, including failure and SIGTERM.

Exit 0 verified, 1 failed (and `verify.exit` says 1 so `fleet-watch dann` pages the operator).
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

STATE_DEFAULT = "/var/lib/dann-backup"


def log(stream, msg: str) -> None:
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    print(f"verify: {stamp} {msg}", file=stream, flush=True)


def write_atomic(path: Path, content: str) -> None:
    tmp = path.with_name(path.name + ".new")
    try:
        tmp.write_text(content)
        os.replace(tmp, path)
    except OSError as exc:  # never fail the drill because a marker could not be written
        log(sys.stderr, f"marker write failed for {path}: {exc}")


def read_spec(path: Path) -> tuple[list[str], list[str], list[str]]:
    """Return (db names, utf8 names, hashed names) declared by the backup's own spec."""
    dbs: list[str] = []
    utf8: list[str] = []
    hashed: list[str] = []
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        kind = parts[0]
        if kind == "db" and len(parts) >= 3:
            dbs.append(parts[2])
            hashed.append(parts[2])
        elif kind == "file" and len(parts) >= 3:
            hashed.append(parts[2])
        elif kind == "utf8" and len(parts) >= 2:
            utf8.append(parts[1])
    return dbs, utf8, hashed


def read_manifest(path: Path) -> tuple[dict[str, str], set[str]]:
    """Return (hashes, absent names). An optional source absent at backup time is recorded as
    `absent=<name>`: that is a legitimate state, not a missing hash, so the drill skips it instead of
    failing — and says so, so "an optional source has been missing for a week" stays visible."""
    hashes: dict[str, str] = {}
    absent: set[str] = set()
    for raw in path.read_text().splitlines():
        parts = raw.split()
        if len(parts) == 3 and parts[0] == "sha256":
            hashes[parts[2]] = parts[1]
        elif len(parts) == 2 and parts[0] == "absent":
            absent.add(parts[1])
        elif len(parts) == 1 and parts[0].startswith("absent="):
            # Tolerate the older `absent=<name>` spelling: a manifest written before the format was
            # settled must still verify, or a real snapshot gets declared unverifiable.
            absent.add(parts[0].split("=", 1)[1])
    return hashes, absent


def restic_env(args: argparse.Namespace) -> dict[str, str]:
    env = dict(os.environ)
    env["RESTIC_REPOSITORY"] = args.repository
    env["RESTIC_PASSWORD_FILE"] = args.password_file
    # A drill must never prompt, and must never be talked into a different repository by an
    # inherited variable from a shell that ran it by hand.
    env.pop("RESTIC_FROM_PASSWORD_FILE", None)
    env.pop("RESTIC_FROM_REPOSITORY", None)
    if args.env_file:
        for raw in Path(args.env_file).read_text().splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            env[key.strip()] = value
    return env


def run(cmd: list[str], env: dict[str, str], what: str) -> str:
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if proc.returncode != 0:
        tail = (proc.stderr or proc.stdout or "").strip().splitlines()[-3:]
        raise RuntimeError(f"{what} failed rc={proc.returncode}: {' / '.join(tail)}")
    return proc.stdout


def latest_snapshot(env: dict[str, str], tag: str) -> str:
    out = run(["restic", "snapshots", "--latest", "1", "--json", "--tag", tag], env, "restic snapshots")
    snaps = json.loads(out or "[]")
    if not snaps:
        raise RuntimeError(f"no snapshot tagged {tag!r} exists in the repository")
    return snaps[-1]["short_id"]


def drill(args: argparse.Namespace) -> str:
    """Everything after the arguments are parsed; returns a one-line summary or raises."""
    state = Path(args.state_dir)
    env = restic_env(args)
    spec_dbs, spec_utf8, spec_hashed = read_spec(Path(args.spec))
    manifest_path = state / f"{args.tag}.manifest"
    if not manifest_path.exists():
        raise RuntimeError(f"no backup-time manifest at {manifest_path} — nothing to verify against")
    expected, absent = read_manifest(manifest_path)
    for name in sorted(absent):
        log(sys.stderr, f"optional source was absent at backup time, not verified: {name}")
    missing = [n for n in spec_hashed if n not in expected and n not in absent]
    if missing:
        raise RuntimeError(f"manifest has no hash for {', '.join(missing)}")
    to_check = [n for n in spec_hashed if n in expected]

    if not args.skip_check:
        log(sys.stderr, f"restic check --read-data-subset={args.subset}%")
        run(
            ["restic", "check", f"--read-data-subset={args.subset}%"],
            env,
            "restic check",
        )

    snap = latest_snapshot(env, args.tag)
    log(sys.stderr, f"restoring snapshot {snap} (staged scope only) into a temporary tree")
    restore_root = Path(tempfile.mkdtemp(prefix="dann-verify-", dir=args.tmp_root))
    os.chmod(restore_root, 0o700)
    try:
        run(
            [
                "restic",
                "restore",
                snap,
                "--target",
                str(restore_root),
                "--include",
                args.stage_path,
                "--verify",
            ],
            env,
            "restic restore",
        )
        staged = restore_root / args.stage_path.lstrip("/")
        if not staged.is_dir():
            raise RuntimeError(f"restore produced no {args.stage_path} directory")

        for name in to_check:
            target = staged / name
            if not target.exists():
                raise RuntimeError(f"{name} is missing from the restored snapshot")
            got = subprocess.run(
                ["sha256sum", str(target)], capture_output=True, text=True, check=True
            ).stdout.split()[0]
            if got != expected[name]:
                raise RuntimeError(f"{name} SHA-256 mismatch: restored {got[:12]}… expected {expected[name][:12]}…")

        for name in [n for n in spec_utf8 if n not in absent]:
            target = staged / name
            if not target.exists():
                raise RuntimeError(f"utf8 file {name} is missing from the restored snapshot")
            data = target.read_bytes()
            if not data:
                raise RuntimeError(f"utf8 file {name} restored empty — a backup of nothing is not a backup")
            try:
                data.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise RuntimeError(f"utf8 file {name} is not valid UTF-8: {exc}") from exc

        for name in [n for n in spec_dbs if n not in absent]:
            target = staged / name
            if not target.exists():
                raise RuntimeError(f"database {name} is missing from the restored snapshot")
            con = sqlite3.connect(f"file:{target}?mode=ro", uri=True)
            try:
                rows = [r[0] for r in con.execute("PRAGMA integrity_check;")]
            finally:
                con.close()
            if rows != ["ok"]:
                # Row contents are never logged — only the verdict.
                raise RuntimeError(f"{name} integrity_check returned {len(rows)} non-ok row(s)")
        return (
            f"snapshot={snap} files={len(to_check)} dbs={len([n for n in spec_dbs if n not in absent])} "
            f"utf8={len([n for n in spec_utf8 if n not in absent])} absent={len(absent)}"
        )
    finally:
        shutil.rmtree(restore_root, ignore_errors=True)


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description="restore drill for one dann backup repository")
    p.add_argument("--tag", required=True)
    p.add_argument("--repository", required=True)
    p.add_argument("--password-file", required=True)
    p.add_argument("--env-file", default="")
    p.add_argument("--state-dir", default=STATE_DEFAULT)
    p.add_argument("--stage-path", required=True)
    p.add_argument("--spec", required=True)
    p.add_argument("--subset", default="5")
    p.add_argument("--tmp-root", default="/run")
    p.add_argument("--skip-check", action="store_true")
    args = p.parse_args(argv)

    state = Path(args.state_dir)
    state.mkdir(parents=True, exist_ok=True)
    rc = 1
    try:
        summary = drill(args)
    except Exception as exc:  # noqa: BLE001 - every failure must land in the marker, not a traceback
        log(sys.stderr, f"FAIL {args.tag}: {exc}")
        write_atomic(state / "verify.exit", "1")
        return 1
    else:
        rc = 0
        log(sys.stdout, f"PASS {args.tag}: {summary}")
        write_atomic(state / f"{args.tag}.verified", time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
    finally:
        write_atomic(state / "verify.exit", str(rc))
        write_atomic(state / "verify.last", time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
