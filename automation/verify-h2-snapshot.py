#!/usr/bin/env python3
"""Validate an H2 MVStore copy with H2's own recovery tools, offline.

This is the database-level check the stable-copy helper cannot provide. It
never opens the live database and never mounts live server data:

* the input is a staged or archived copy, copied again into a private 0700
  temporary directory;
* the pinned H2 driver is copied into that directory too;
* a throwaway container runs with ``--network none --pull=never --read-only``,
  no published ports, no capabilities and only that directory mounted;
* H2 ``Recover`` produces a script, ``RunScript`` rebuilds a database from it,
  and a ``Shell`` query confirms the rebuilt database has user tables.

What a pass proves: H2's recovery path can read this file and rebuild a database
containing at least ``--min-tables`` tables. It does **not** prove that the last
committed transaction is present, or that a byte copy taken while the server was
writing is a transactionally consistent point in time. Only a stopped-server
copy or the plugin's own logical export (``/lp export``) gives that guarantee.

Only allowlisted status is printed; file and database contents never are.

Exit codes: 0 verified, 2 usage or unsafe input, 3 recovery failed,
4 required tooling is unavailable.

Usage:
    verify-h2-snapshot.py --db PATH --h2-jar PATH --image IMAGE
    verify-h2-snapshot.py --archive PATH --member PATH --h2-jar PATH --image IMAGE
    [--min-tables N] [--timeout N] [--max-bytes N]
"""

from __future__ import annotations

import argparse
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

DEFAULT_MIN_TABLES = 1
DEFAULT_TIMEOUT = 300
DEFAULT_MAX_BYTES = 512 * 1024 * 1024

VERIFY_SCRIPT = """#!/bin/sh
set -eu
cd /work
java -cp /work/h2.jar org.h2.tools.Recover -dir /work -db snapshot >recover.out 2>recover.err
test -s snapshot.h2.sql
java -cp /work/h2.jar org.h2.tools.RunScript -url jdbc:h2:/work/rebuilt -user sa -password "" -script /work/snapshot.h2.sql >run.out 2>run.err
test -s rebuilt.mv.db
java -cp /work/h2.jar org.h2.tools.Shell -url jdbc:h2:/work/rebuilt -user sa -password "" -sql "SELECT COUNT(*) FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA = 'PUBLIC'" >check.out 2>check.err
"""


def die(message: str, code: int) -> None:
    print(f"verify-h2-snapshot: {message}", file=sys.stderr)
    raise SystemExit(code)


def require_regular(path: pathlib.Path, label: str) -> os.stat_result:
    try:
        info = os.lstat(path)
    except OSError as error:
        die(f"{label} cannot be inspected: {error.strerror}", 2)
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        die(f"{label} must be a regular, non-symlink file: {path}", 2)
    if info.st_size < 1:
        die(f"{label} is empty: {path}", 2)
    return info


def copy_bounded(source: object, destination: pathlib.Path, max_bytes: int) -> int:
    total = 0
    with destination.open("xb") as out:
        while chunk := source.read(1024 * 1024):
            total += len(chunk)
            if total > max_bytes:
                die(f"database copy exceeds the {max_bytes} byte safety bound", 2)
            out.write(chunk)
    if total < 1:
        die("database copy is empty", 2)
    os.chmod(destination, 0o600)
    return total


def stage_input(args: argparse.Namespace, work: pathlib.Path) -> int:
    destination = work / "snapshot.mv.db"
    if args.db is not None:
        source_path = pathlib.Path(args.db)
        info = require_regular(source_path, "database copy")
        if info.st_size > args.max_bytes:
            die(f"database copy exceeds the {args.max_bytes} byte safety bound", 2)
        with source_path.open("rb") as source:
            return copy_bounded(source, destination, args.max_bytes)
    archive = pathlib.Path(args.archive)
    require_regular(archive, "archive")
    with tarfile.open(archive, "r:gz") as tf:
        try:
            member = tf.getmember(args.member)
        except KeyError:
            die(f"archive does not contain {args.member!r}", 2)
        pure = pathlib.PurePosixPath(member.name)
        if pure.is_absolute() or ".." in pure.parts or not member.isfile():
            die(f"archive member is not a safe regular file: {member.name!r}", 2)
        source = tf.extractfile(member)
        if source is None:
            die(f"cannot read archive member: {member.name}", 2)
        with source:
            return copy_bounded(source, destination, args.max_bytes)


def docker_image_id(image: str) -> str:
    try:
        result = subprocess.run(
            ["docker", "image", "inspect", "--format", "{{.Id}}", image],
            capture_output=True, text=True, check=False,
        )
    except FileNotFoundError:
        die("docker is not available", 4)
    if result.returncode != 0:
        die(f"image is not present locally: {image}", 4)
    image_id = result.stdout.strip()
    if not image_id:
        die(f"could not identify the local image: {image}", 4)
    return image_id


def main() -> int:
    parser = argparse.ArgumentParser(add_help=True)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--db")
    source.add_argument("--archive")
    parser.add_argument("--member")
    parser.add_argument("--h2-jar", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--min-tables", type=int, default=DEFAULT_MIN_TABLES)
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    parser.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    args = parser.parse_args()
    if (args.archive is None) != (args.member is None):
        die("--archive requires --member and --member requires --archive", 2)
    if args.min_tables < 1 or args.min_tables > 10000:
        die("--min-tables must be between 1 and 10000", 2)
    if args.timeout < 10 or args.timeout > 1800:
        die("--timeout must be between 10 and 1800 seconds", 2)
    if args.max_bytes < 1:
        die("--max-bytes must be positive", 2)
    jar = pathlib.Path(args.h2_jar)
    require_regular(jar, "H2 driver jar")
    image_id = docker_image_id(args.image)
    os.umask(0o077)

    work = pathlib.Path(tempfile.mkdtemp(prefix="mc-h2-verify-"))
    name = f"mc-h2-verify-{os.getpid()}"
    try:
        os.chmod(work, 0o700)
        size = stage_input(args, work)
        shutil.copyfile(jar, work / "h2.jar")
        os.chmod(work / "h2.jar", 0o600)
        script = work / "verify.sh"
        script.write_text(VERIFY_SCRIPT, encoding="utf-8")
        os.chmod(script, 0o700)
        command = [
            "docker", "run", "--rm", "--name", name,
            "--network", "none", "--pull=never", "--read-only",
            "--user", f"{os.getuid()}:{os.getgid()}",
            "--cap-drop=ALL", "--security-opt=no-new-privileges",
            "-e", "HOME=/tmp",
            "--tmpfs", "/tmp:rw,noexec,nosuid,size=64m",
            "-v", f"{work}:/work:rw",
            "--entrypoint", "/bin/sh",
            args.image, "/work/verify.sh",
        ]
        try:
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=args.timeout, check=False
            )
        except subprocess.TimeoutExpired:
            subprocess.run(["docker", "rm", "-f", name], capture_output=True, check=False)
            die(f"recovery exceeded the {args.timeout}s timeout", 3)
        if result.returncode != 0:
            stage = "recover" if not (work / "snapshot.h2.sql").exists() else "rebuild"
            die(f"H2 {stage} failed (container exit {result.returncode})", 3)
        check = work / "check.out"
        lines = check.read_text(encoding="utf-8", errors="replace").splitlines()
        tables = None
        if len(lines) >= 2 and lines[1].strip().isdigit():
            tables = int(lines[1].strip())
        if tables is None or tables < args.min_tables:
            die(
                f"recovered database has {tables if tables is not None else 'no readable'} "
                f"user tables (minimum {args.min_tables})",
                3,
            )
        print(f"h2_recover=ok tables={tables} db_bytes={size} image_id={image_id}")
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
