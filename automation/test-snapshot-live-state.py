#!/usr/bin/env python3
"""Synthetic checks for snapshot-live-state.py.

Every case runs the real helper as a subprocess against a temporary directory;
nothing here reads or writes live server data.
"""

import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

HELPER = Path(__file__).with_name("snapshot-live-state.py")


def run_helper(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(HELPER), *args],
        capture_output=True,
        text=True,
        check=False,
    )


class SnapshotLiveStateTests(unittest.TestCase):
    def setUp(self) -> None:
        self._temporary = tempfile.TemporaryDirectory(prefix="snapshot-live-state-test-")
        self.root = Path(self._temporary.name)

    def tearDown(self) -> None:
        self._temporary.cleanup()

    def test_stable_file_is_copied_privately(self) -> None:
        source = self.root / "state.mv.db"
        source.write_bytes(b"stable-state" * 1024)
        destination = self.root / "copy.mv.db"
        result = run_helper("--src", str(source), "--dst", str(destination))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, r"^method=stable-copy bytes=[1-9][0-9]*\n$")
        self.assertEqual(destination.read_bytes(), source.read_bytes())
        self.assertEqual(destination.stat().st_mode & 0o777, 0o600)

    def test_sqlite_snapshot_is_consistent_with_a_concurrent_writer(self) -> None:
        source = self.root / "history.db"
        connection = sqlite3.connect(source)
        connection.execute("CREATE TABLE history (player TEXT PRIMARY KEY, seen INTEGER)")
        connection.executemany(
            "INSERT INTO history VALUES (?, ?)", [("one", 1), ("two", 2), ("three", 3)]
        )
        connection.commit()
        connection.close()

        stop = threading.Event()
        errors: list[BaseException] = []

        def writer() -> None:
            try:
                handle = sqlite3.connect(source, timeout=10)
                try:
                    for index in range(500):
                        handle.execute(
                            "INSERT INTO history VALUES (?, ?)", (f"late-{index}", index)
                        )
                        handle.commit()
                        if stop.is_set():
                            break
                finally:
                    handle.close()
            except BaseException as error:  # pragma: no cover - reported below
                errors.append(error)

        thread = threading.Thread(target=writer)
        thread.start()
        try:
            destination = self.root / "history-copy.db"
            result = run_helper("--src", str(source), "--dst", str(destination))
        finally:
            stop.set()
            thread.join(timeout=30)
        self.assertEqual(errors, [])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, r"^method=sqlite-backup bytes=[1-9][0-9]*\n$")
        check = sqlite3.connect(destination)
        try:
            self.assertEqual(check.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertGreaterEqual(check.execute("SELECT count(*) FROM history").fetchone()[0], 3)
        finally:
            check.close()

    def test_file_changing_during_copy_is_rejected(self) -> None:
        source = self.root / "moving.mv.db"
        size = 32 * 1024 * 1024
        source.write_bytes(b"\x00" * size)
        stop = threading.Event()
        writer_started = threading.Event()

        def writer() -> None:
            with source.open("r+b") as handle:
                offset = 0
                while not stop.is_set():
                    handle.seek(offset % size)
                    handle.write(b"changed!")
                    handle.flush()
                    # Touch the mtime too: a fast copy can otherwise finish
                    # inside one kernel timestamp tick and look stable.
                    os.utime(source, None)
                    offset += 4096
                    writer_started.set()

        thread = threading.Thread(target=writer, daemon=True)
        thread.start()
        self.assertTrue(writer_started.wait(5), "the writer did not start")
        try:
            destination = self.root / "moving-copy.mv.db"
            result = run_helper("--src", str(source), "--dst", str(destination), "--attempts", "1")
        finally:
            stop.set()
            thread.join(timeout=30)
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertFalse(destination.exists())

    def test_hot_source_cannot_exceed_the_total_deadline(self) -> None:
        source = self.root / "hot.mv.db"
        size = 16 * 1024 * 1024
        source.write_bytes(b"\x00" * size)
        stop = threading.Event()
        writer_started = threading.Event()

        def writer() -> None:
            with source.open("r+b") as handle:
                offset = 0
                while not stop.is_set():
                    handle.seek(offset % size)
                    handle.write(b"hot!")
                    handle.flush()
                    os.utime(source, None)
                    offset += 4096
                    writer_started.set()

        thread = threading.Thread(target=writer, daemon=True)
        thread.start()
        self.assertTrue(writer_started.wait(5), "the writer did not start")
        started = time.monotonic()
        try:
            destination = self.root / "hot-copy.mv.db"
            result = run_helper(
                "--src", str(source), "--dst", str(destination),
                "--attempts", "50", "--deadline-seconds", "1",
            )
        finally:
            stop.set()
            thread.join(timeout=30)
        elapsed = time.monotonic() - started
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("deadline", result.stderr)
        self.assertLess(elapsed, 8, "the deadline must bound the whole run")
        self.assertFalse(destination.exists())

    def test_deadline_argument_is_bounded(self) -> None:
        source = self.root / "state.mv.db"
        source.write_bytes(b"state")
        for value in ("0", "901", "-1"):
            with self.subTest(value=value):
                destination = self.root / f"copy-{value}.mv.db"
                result = run_helper(
                    "--src", str(source), "--dst", str(destination),
                    "--deadline-seconds", value,
                )
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(destination.exists())

    def test_stable_copy_succeeds_inside_a_finite_deadline(self) -> None:
        source = self.root / "state.mv.db"
        source.write_bytes(b"stable-state" * 1024)
        destination = self.root / "copy.mv.db"
        result = run_helper(
            "--src", str(source), "--dst", str(destination), "--deadline-seconds", "10"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, r"^method=stable-copy bytes=[1-9][0-9]*\n$")

    def test_corrupt_sqlite_is_rejected_without_a_partial_copy(self) -> None:
        source = self.root / "broken.db"
        source.write_bytes(b"SQLite format 3\x00" + b"not a database" * 64)
        destination = self.root / "broken-copy.db"
        result = run_helper("--src", str(source), "--dst", str(destination), "--attempts", "1")
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertFalse(destination.exists())

    def test_symlink_source_is_rejected(self) -> None:
        real = self.root / "real.db"
        real.write_bytes(b"state")
        link = self.root / "link.db"
        link.symlink_to(real)
        destination = self.root / "copy.db"
        result = run_helper("--src", str(link), "--dst", str(destination))
        self.assertEqual(result.returncode, 2)
        self.assertFalse(destination.exists())

    def test_directory_source_is_rejected(self) -> None:
        directory = self.root / "data"
        directory.mkdir()
        destination = self.root / "copy.db"
        result = run_helper("--src", str(directory), "--dst", str(destination))
        self.assertEqual(result.returncode, 2)
        self.assertFalse(destination.exists())

    def test_existing_destination_is_rejected(self) -> None:
        source = self.root / "state.mv.db"
        source.write_bytes(b"state")
        destination = self.root / "copy.mv.db"
        destination.write_bytes(b"sentinel")
        result = run_helper("--src", str(source), "--dst", str(destination))
        self.assertEqual(result.returncode, 2)
        self.assertEqual(destination.read_bytes(), b"sentinel")


if __name__ == "__main__":
    unittest.main(verbosity=2)
