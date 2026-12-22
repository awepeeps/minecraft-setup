#!/usr/bin/env python3
"""Synthetic checks for verify-h2-snapshot.py.

The suite is environment-gated: it runs only when H2_TEST_IMAGE names a locally
present image and H2_TEST_JAR names a local H2 driver jar. Otherwise it skips,
so the normal mock suite stays portable. It creates its own synthetic H2
database in a private temporary directory and never reads server data.
"""

from __future__ import annotations

import io
import os
import pathlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

TOOL = pathlib.Path(__file__).with_name("verify-h2-snapshot.py")
IMAGE = os.environ.get("H2_TEST_IMAGE", "")
JAR = os.environ.get("H2_TEST_JAR", "")


def docker_ready() -> bool:
    if not IMAGE or not JAR:
        return False
    if shutil.which("docker") is None or not pathlib.Path(JAR).is_file():
        return False
    result = subprocess.run(
        ["docker", "image", "inspect", IMAGE], capture_output=True, check=False
    )
    return result.returncode == 0


@unittest.skipUnless(
    docker_ready(),
    "set H2_TEST_IMAGE to a local pinned image and H2_TEST_JAR to a local H2 driver jar",
)
class VerifyH2SnapshotTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._temporary = tempfile.TemporaryDirectory(prefix="verify-h2-test-")
        cls.root = pathlib.Path(cls._temporary.name)
        os.chmod(cls.root, 0o700)
        cls.jar = cls.root / "h2.jar"
        shutil.copyfile(JAR, cls.jar)
        os.chmod(cls.jar, 0o600)
        cls.source = cls.root / "source.mv.db"
        subprocess.run(
            [
                "docker", "run", "--rm", "--network", "none", "--pull=never",
                "--read-only", "--user", f"{os.getuid()}:{os.getgid()}",
                "--cap-drop=ALL", "--security-opt=no-new-privileges",
                "-e", "HOME=/tmp",
                "--tmpfs", "/tmp:rw,noexec,nosuid,size=64m",
                "-v", f"{cls.root}:/work:rw",
                "--entrypoint", "java", IMAGE,
                "-cp", "/work/h2.jar", "org.h2.tools.Shell",
                "-url", "jdbc:h2:/work/source", "-user", "sa", "-password", "",
                "-sql", "CREATE TABLE t(id INT PRIMARY KEY, v VARCHAR); "
                        "INSERT INTO t VALUES (1, 'synthetic');",
            ],
            capture_output=True, check=True, timeout=120,
        )
        os.chmod(cls.source, 0o600)
        cls.archive = cls.root / "archive.tar.gz"
        with tarfile.open(cls.archive, "w:gz") as tf:
            tf.add(cls.source, arcname="plugins/LuckPerms/luckperms-h2-v2.mv.db")

    @classmethod
    def tearDownClass(cls) -> None:
        cls._temporary.cleanup()

    def run_tool(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(TOOL), *arguments, "--h2-jar", str(self.jar), "--image", IMAGE],
            capture_output=True, text=True, check=False, timeout=180,
        )

    def test_synthetic_database_is_recoverable(self) -> None:
        result = self.run_tool("--db", str(self.source), "--min-tables", "1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(
            result.stdout,
            r"^h2_recover=ok tables=[1-9][0-9]* db_bytes=[1-9][0-9]* "
            r"image_id=sha256:[0-9a-f]+\n$",
        )

    def test_minimum_table_count_is_enforced(self) -> None:
        result = self.run_tool("--db", str(self.source), "--min-tables", "2")
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("user tables", result.stderr)

    def test_garbage_is_not_recoverable(self) -> None:
        garbage = self.root / "garbage.mv.db"
        garbage.write_bytes(b"not an h2 database\n")
        result = self.run_tool("--db", str(garbage))
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertNotIn("h2_recover=ok", result.stdout)

    def test_truncated_database_is_not_recoverable(self) -> None:
        truncated = self.root / "truncated.mv.db"
        truncated.write_bytes(self.source.read_bytes()[:4096])
        result = self.run_tool("--db", str(truncated))
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertNotIn("h2_recover=ok", result.stdout)

    def test_empty_and_symlink_inputs_are_refused(self) -> None:
        empty = self.root / "empty.mv.db"
        empty.write_bytes(b"")
        self.assertEqual(self.run_tool("--db", str(empty)).returncode, 2)
        link = self.root / "link.mv.db"
        link.symlink_to(self.source)
        self.assertEqual(self.run_tool("--db", str(link)).returncode, 2)

    def test_archive_member_is_validated(self) -> None:
        result = self.run_tool(
            "--archive", str(self.archive),
            "--member", "plugins/LuckPerms/luckperms-h2-v2.mv.db",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("h2_recover=ok", result.stdout)

    def test_archive_missing_member_is_refused(self) -> None:
        result = self.run_tool(
            "--archive", str(self.archive), "--member", "plugins/LuckPerms/absent.mv.db"
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("does not contain", result.stderr)

    def test_archive_traversal_is_refused(self) -> None:
        archive = self.root / "traversal.tar.gz"
        payload = self.source.read_bytes()
        with tarfile.open(archive, "w:gz") as tf:
            info = tarfile.TarInfo("../evil.mv.db")
            info.size = len(payload)
            tf.addfile(info, io.BytesIO(payload))
        result = self.run_tool("--archive", str(archive), "--member", "../evil.mv.db")
        self.assertEqual(result.returncode, 2)
        self.assertIn("safe regular file", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
