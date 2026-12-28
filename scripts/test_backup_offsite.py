#!/usr/bin/env python3
"""Black-box safety tests for scripts/backup-offsite.sh (stdlib only)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("backup-offsite.sh")


class OffsiteBackupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="offsite-backup-test-")
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.backup_dir = self.root / "backups"
        self.backup_dir.mkdir()
        self.dump = self.backup_dir / "ktm_bus_route_finder-20261228T120000Z.dump"
        self.dump.write_bytes(b"verified-custom-format-dump\nwith-data\n")
        self.dump.chmod(0o600)

        self.config = self.root / "rclone.conf"
        self.config.write_text("[offsite]\ntype = mock\n", encoding="utf-8")
        self.config.chmod(0o600)
        self.remote_root = self.root / "remote"
        self.remote_root.mkdir()
        self.log = self.root / "rclone-commands.jsonl"

        self._write_executable(
            self.bin / "age",
            """#!/usr/bin/env python3
import os
from pathlib import Path
import sys
args = sys.argv[1:]
if os.environ.get("MOCK_AGE_FAIL") == "1":
    raise SystemExit(12)
recipient = args[args.index("--recipient") + 1]
output = Path(args[args.index("--output") + 1])
source = Path(args[-1])
if recipient != "age1-test-recipient":
    raise SystemExit(13)
output.write_bytes(b"AGE-MOCK-ENCRYPTED\\n" + source.read_bytes())
""",
        )
        self._write_executable(
            self.bin / "rclone",
            """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import shutil
import sys
args = sys.argv[1:]
with open(os.environ["MOCK_RCLONE_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps(args) + "\\n")
def remote_file(value):
    if ":" not in value:
        raise SystemExit(20)
    name, relative = value.split(":", 1)
    if not name or not relative or relative.startswith("/"):
        raise SystemExit(21)
    return Path(os.environ["MOCK_REMOTE_ROOT"]) / name / relative
if not args:
    raise SystemExit(2)
if args[0] == "copyto":
    if "--immutable" not in args:
        raise SystemExit(22)
    source = Path(args[-2])
    target = remote_file(args[-1])
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        if target.read_bytes() != source.read_bytes():
            print("immutable destination collision", file=sys.stderr)
            raise SystemExit(23)
    else:
        shutil.copyfile(source, target)
elif args[0] == "check":
    if "--download" not in args or "--one-way" not in args:
        raise SystemExit(24)
    if os.environ.get("MOCK_RCLONE_CHECK_FAIL") == "1":
        print("simulated remote verification failure", file=sys.stderr)
        raise SystemExit(25)
    source_dir = Path(args[-2])
    target_dir = remote_file(args[-1])
    source_files = [item for item in source_dir.iterdir() if item.is_file()]
    if not source_dir.is_dir() or len(source_files) != 1 or not target_dir.is_dir():
        raise SystemExit(26)
    target = target_dir / source_files[0].name
    if not target.is_file() or target.read_bytes() != source_files[0].read_bytes():
        raise SystemExit(28)
else:
    print("unexpected rclone command: " + args[0], file=sys.stderr)
    raise SystemExit(27)
""",
        )

        self.env = os.environ.copy()
        self.env["PATH"] = f"{self.bin}{os.pathsep}{self.env.get('PATH', '')}"
        self.env["RCLONE_CONFIG"] = str(self.config)
        self.env["BACKUP_REMOTE"] = "offsite:bucket/ktm-bus/database"
        self.env["BACKUP_AGE_RECIPIENT"] = "age1-test-recipient"
        self.env["MOCK_REMOTE_ROOT"] = str(self.remote_root)
        self.env["MOCK_RCLONE_LOG"] = str(self.log)

    def tearDown(self) -> None:
        self.temp.cleanup()

    @staticmethod
    def _write_executable(path: Path, content: str) -> None:
        path.write_text(content, encoding="utf-8")
        path.chmod(0o700)

    def run_backup(self, file: Path | None = None, **overrides: str) -> subprocess.CompletedProcess[str]:
        env = self.env.copy()
        env.update(overrides)
        return subprocess.run(
            ["bash", str(SCRIPT), str(file or self.dump)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def remote_destination(self) -> Path:
        return self.remote_root / "offsite" / "bucket/ktm-bus/database" / (self.dump.name + ".age")

    def commands(self) -> list[list[str]]:
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]

    def test_upload_encrypts_checks_and_keeps_local_source(self) -> None:
        result = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("off-host backup encrypted and verified", result.stdout)
        self.assertTrue(self.dump.exists())
        self.assertEqual(self.dump.read_bytes(), b"verified-custom-format-dump\nwith-data\n")
        remote = self.remote_destination()
        self.assertTrue(remote.is_file())
        self.assertEqual(
            remote.read_bytes(),
            b"AGE-MOCK-ENCRYPTED\nverified-custom-format-dump\nwith-data\n",
        )
        commands = self.commands()
        self.assertEqual([command[0] for command in commands], ["copyto", "check"])
        self.assertIn("--immutable", commands[0])
        self.assertIn("--download", commands[1])
        self.assertIn("--one-way", commands[1])
        self.assertFalse(any(command[0] in {"delete", "purge", "sync", "move"} for command in commands))

    def test_remote_verification_failure_keeps_local_dump(self) -> None:
        result = self.run_backup(MOCK_RCLONE_CHECK_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.dump.is_file())
        self.assertTrue(self.remote_destination().is_file())
        self.assertEqual([command[0] for command in self.commands()], ["copyto", "check"])

    def test_immutable_collision_never_overwrites_existing_remote_object(self) -> None:
        remote = self.remote_destination()
        remote.parent.mkdir(parents=True)
        remote.write_bytes(b"previous-object-must-not-change")
        result = self.run_backup()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(remote.read_bytes(), b"previous-object-must-not-change")
        self.assertTrue(self.dump.is_file())
        self.assertEqual([command[0] for command in self.commands()], ["copyto"])

    def test_rejects_rclone_config_readable_by_group_or_other(self) -> None:
        self.config.chmod(0o644)
        result = self.run_backup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rclone config must not be accessible", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_rejects_symlink_as_local_backup(self) -> None:
        link = self.backup_dir / "linked.dump"
        link.symlink_to(self.dump)
        result = self.run_backup(link)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing a symlink", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_rejects_remote_path_traversal(self) -> None:
        result = self.run_backup(BACKUP_REMOTE="offsite:bucket/../escape")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("'.' or '..' path components", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_rejects_non_remote_destination(self) -> None:
        result = self.run_backup(BACKUP_REMOTE="/mnt/backup-copy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rclone remote:path form", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_rejects_missing_encryption_recipient(self) -> None:
        result = self.run_backup(BACKUP_AGE_RECIPIENT="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("public age recipient", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_rejects_loose_local_backup_permissions(self) -> None:
        self.dump.chmod(0o644)
        result = self.run_backup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("local backup must not be accessible", result.stderr)
        self.assertEqual(self.commands(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
