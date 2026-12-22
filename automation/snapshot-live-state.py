#!/usr/bin/env python3
"""Copy one live server-state file into a backup staging directory.

Two strategies are used, because the server keeps running during a backup:

* SQLite databases (``SQLite format 3`` header) are copied with the SQLite
  online backup API from a read-only connection, then checked with
  ``PRAGMA integrity_check``. This is consistent even while another process
  writes to the live database.
* Every other file (for example LuckPerms' H2 MVStore ``.mv.db``) gets a
  best-effort stable copy: the file is copied once, re-read, and accepted only
  when the inode, size and mtime are identical across three ``stat`` calls and
  both source hashes match. This excludes an obvious torn read but is not a
  database-level consistency check: ``mtime_ns`` has coarse kernel granularity,
  a write confined to already-read regions is invisible to the re-read, and the
  helper has no transaction or commit awareness. Treat such a copy as unverified
  unless a database-level check has been run against it.

Every run has a finite total deadline (``--deadline-seconds``, default 120 s,
maximum 900 s) measured with a monotonic clock. The deadline is checked inside
the copy and hash loops and in the SQLite backup progress callback, so a hot or
slow source cannot hold the caller's ``save-off`` window open indefinitely.

The helper prints one allowlisted metadata line and never prints file content:

    method=<sqlite-backup|stable-copy> bytes=<n>

Exit codes: 0 success, 2 unsafe input or usage, 3 no consistent snapshot within
the deadline.

Usage:
    snapshot-live-state.py --src PATH --dst PATH [--attempts N] [--max-bytes N]
                           [--deadline-seconds N]
"""

from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import sqlite3
import stat
import sys
import time
import urllib.parse

SQLITE_MAGIC = b"SQLite format 3\x00"
DEFAULT_ATTEMPTS = 5
DEFAULT_MAX_BYTES = 512 * 1024 * 1024
DEFAULT_DEADLINE_SECONDS = 120
MAX_DEADLINE_SECONDS = 900
RETRY_DELAY_SECONDS = 0.25


class SnapshotDeadline(Exception):
    """The total snapshot deadline expired."""


def die(message: str, code: int) -> None:
    print(f"snapshot-live-state: {message}", file=sys.stderr)
    raise SystemExit(code)


class Deadline:
    def __init__(self, seconds: int) -> None:
        self.seconds = seconds
        self._end = time.monotonic() + seconds

    def remaining(self) -> float:
        return self._end - time.monotonic()

    def check(self, activity: str) -> None:
        if self.remaining() <= 0:
            raise SnapshotDeadline(
                f"total deadline of {self.seconds}s exceeded while {activity}"
            )


def require_regular_file(path: pathlib.Path, label: str) -> os.stat_result:
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        die(f"{label} does not exist: {path}", 2)
    except OSError as error:
        die(f"{label} cannot be inspected: {error.strerror}", 2)
    if stat.S_ISLNK(info.st_mode):
        die(f"{label} must not be a symlink: {path}", 2)
    if not stat.S_ISREG(info.st_mode):
        die(f"{label} must be a regular file: {path}", 2)
    return info


def stable_identity(info: os.stat_result) -> tuple[int, int, int, int]:
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns)


def hash_file(path: pathlib.Path, max_bytes: int, deadline: Deadline) -> tuple[bytes, int]:
    digest = hashlib.sha256()
    total = 0
    with path.open("rb") as stream:
        while True:
            deadline.check("verifying the source")
            chunk = stream.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                die(f"source file exceeds the {max_bytes} byte safety bound", 2)
            digest.update(chunk)
    return digest.digest(), total


def copy_and_hash(
    src: pathlib.Path, dst: pathlib.Path, max_bytes: int, deadline: Deadline
) -> tuple[bytes, int]:
    digest = hashlib.sha256()
    total = 0
    with src.open("rb") as source, dst.open("xb") as target:
        while True:
            deadline.check("copying the file")
            chunk = source.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                die(f"source file exceeds the {max_bytes} byte safety bound", 2)
            digest.update(chunk)
            target.write(chunk)
    return digest.digest(), total


def copy_sqlite(src: pathlib.Path, dst: pathlib.Path, attempts: int, deadline: Deadline) -> int:
    uri = "file:" + urllib.parse.quote(str(src)) + "?mode=ro"
    last_error = "unknown error"
    for _ in range(attempts):
        deadline.check("preparing the SQLite snapshot")
        if dst.exists():
            dst.unlink()
        descriptor = os.open(dst, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        os.close(descriptor)
        connect_timeout = min(30.0, max(1.0, deadline.remaining()))

        def progress(_status: int, _remaining: int, _total: int) -> None:
            deadline.check("copying the SQLite database")

        try:
            source = sqlite3.connect(uri, uri=True, timeout=connect_timeout)
            try:
                target = sqlite3.connect(
                    f"file:{urllib.parse.quote(str(dst))}", uri=True, timeout=connect_timeout
                )
                try:
                    source.backup(target, progress=progress, sleep=0.05)
                    deadline.check("checking the SQLite snapshot")
                    check = target.execute("PRAGMA integrity_check").fetchone()
                finally:
                    target.close()
            finally:
                source.close()
        except SnapshotDeadline:
            dst.unlink(missing_ok=True)
            raise
        except sqlite3.Error as error:
            last_error = str(error)
            dst.unlink(missing_ok=True)
            time.sleep(min(RETRY_DELAY_SECONDS, max(0.0, deadline.remaining())))
            continue
        if not check or check[0] != "ok":
            last_error = f"integrity_check returned {check[0] if check else 'no result'}"
            dst.unlink(missing_ok=True)
            time.sleep(min(RETRY_DELAY_SECONDS, max(0.0, deadline.remaining())))
            continue
        os.chmod(dst, 0o600)
        return dst.stat().st_size
    die(
        f"could not take a consistent SQLite snapshot after {attempts} attempts within "
        f"the {deadline.seconds}s deadline: {last_error}",
        3,
    )


def copy_stable(
    src: pathlib.Path, dst: pathlib.Path, attempts: int, max_bytes: int, deadline: Deadline
) -> int:
    last_reason = "file kept changing"
    for _ in range(attempts):
        deadline.check("starting the stable copy")
        try:
            before = os.stat(src, follow_symlinks=False)
            first_hash, first_size = copy_and_hash(src, dst, max_bytes, deadline)
            middle = os.stat(src, follow_symlinks=False)
            second_hash, second_size = hash_file(src, max_bytes, deadline)
            after = os.stat(src, follow_symlinks=False)
            if (
                stable_identity(before) == stable_identity(middle) == stable_identity(after)
                and first_hash == second_hash
                and first_size == second_size
            ):
                copied_hash, copied_size = hash_file(dst, max_bytes, deadline)
                if copied_hash == first_hash and copied_size == first_size:
                    os.chmod(dst, 0o600)
                    return copied_size
                last_reason = "the written copy differs from the verified read"
            else:
                last_reason = "file changed while it was being copied"
        except SnapshotDeadline:
            dst.unlink(missing_ok=True)
            raise
        dst.unlink(missing_ok=True)
        time.sleep(min(RETRY_DELAY_SECONDS, max(0.0, deadline.remaining())))
    die(
        f"could not take a consistent snapshot after {attempts} attempts within the "
        f"{deadline.seconds}s deadline: {last_reason}",
        3,
    )


def main() -> int:
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument("--src", required=True)
    parser.add_argument("--dst", required=True)
    parser.add_argument("--attempts", type=int, default=DEFAULT_ATTEMPTS)
    parser.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    parser.add_argument("--deadline-seconds", type=int, default=DEFAULT_DEADLINE_SECONDS)
    args = parser.parse_args()
    if args.attempts < 1 or args.attempts > 50:
        die("--attempts must be between 1 and 50", 2)
    if args.max_bytes < 1:
        die("--max-bytes must be positive", 2)
    if args.deadline_seconds < 1 or args.deadline_seconds > MAX_DEADLINE_SECONDS:
        die(f"--deadline-seconds must be between 1 and {MAX_DEADLINE_SECONDS}", 2)
    src = pathlib.Path(args.src)
    dst = pathlib.Path(args.dst)
    require_regular_file(src, "source")
    if dst.exists() or dst.is_symlink():
        die(f"destination already exists: {dst}", 2)
    if not dst.parent.is_dir() or dst.parent.is_symlink():
        die(f"destination directory must be a real directory: {dst.parent}", 2)
    os.umask(0o077)
    deadline = Deadline(args.deadline_seconds)
    with src.open("rb") as stream:
        magic = stream.read(len(SQLITE_MAGIC))
    try:
        if magic == SQLITE_MAGIC:
            size = copy_sqlite(src, dst, args.attempts, deadline)
            method = "sqlite-backup"
        else:
            size = copy_stable(src, dst, args.attempts, args.max_bytes, deadline)
            method = "stable-copy"
    except SnapshotDeadline as error:
        die(str(error), 3)
    print(f"method={method} bytes={size}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
