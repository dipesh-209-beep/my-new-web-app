#!/usr/bin/env python3
"""Black-box safety tests for scripts/restore.sh using a mocked Docker CLI."""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("restore.sh").resolve()

FAKE_DOCKER = r'''#!/usr/bin/env python3
import json
import os
import sys

args = sys.argv[1:]
log_path = os.environ["MOCK_DOCKER_LOG"]
with open(log_path, "a", encoding="utf-8") as log:
    log.write(json.dumps(args) + "\n")

if args and args[0] == "ps":
    print("mockdb")
    raise SystemExit(0)

tools = {"psql", "pg_restore", "createdb", "dropdb"}
try:
    index = next(i for i, value in enumerate(args) if value in tools)
except StopIteration:
    print("unexpected fake docker invocation", args, file=sys.stderr)
    raise SystemExit(90)

command = args[index:]
tool = command[0]

def option_value(name):
    try:
        return command[command.index(name) + 1]
    except (ValueError, IndexError):
        return None

if tool == "psql":
    database = option_value("--dbname")
    query = option_value("-c") or ""
    if database == "postgres":
        if os.environ.get("MOCK_DB_MISSING") != "1":
            print("1")
        raise SystemExit(0)
    if "pg_class" in query:
        if os.environ.get("MOCK_TARGET_INSPECT_FAIL") == "1":
            print("simulated target inspection failure", file=sys.stderr)
            raise SystemExit(2)
        print(os.environ.get("MOCK_TARGET_ROWS", "0"))
        raise SystemExit(0)
    if "stops=" in query:
        print("stops=1")
        raise SystemExit(0)
    if "routes=" in query:
        print("routes=1")
        raise SystemExit(0)
    if database == "targetdb" and "--single-transaction" in command:
        sql = sys.stdin.read()
        with open(os.environ["MOCK_RESTORE_SQL"], "w", encoding="utf-8") as output:
            output.write(sql)
        if os.environ.get("MOCK_TARGET_SQL_FAIL") == "1":
            print("simulated target transaction failure", file=sys.stderr)
            raise SystemExit(1)
        raise SystemExit(0)
    raise SystemExit(0)

if tool == "pg_restore":
    if "--list" in command:
        if os.environ.get("MOCK_LIST_FAIL") == "1":
            print("simulated corrupt archive", file=sys.stderr)
            raise SystemExit(1)
        print("; Archive TOC")
        print("1; 0 12345 TABLE public stops ktm_bus")
        print("2; 0 12346 TABLE DATA public stops ktm_bus")
        raise SystemExit(0)
    database = option_value("--dbname")
    if database and "_restore_verify_" in database:
        if os.environ.get("MOCK_VERIFY_RESTORE_FAIL") == "1":
            print("simulated data restore failure", file=sys.stderr)
            raise SystemExit(1)
        raise SystemExit(0)
    if os.environ.get("MOCK_TARGET_RESTORE_FAIL") == "1":
        print("simulated target restore failure", file=sys.stderr)
        raise SystemExit(1)
    raise SystemExit(0)

if tool in {"createdb", "dropdb"}:
    raise SystemExit(0)

raise SystemExit(91)
'''


class RestoreSafetyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        docker = self.bin_dir / "docker"
        docker.write_text(FAKE_DOCKER, encoding="utf-8")
        docker.chmod(0o755)

        self.env_file = self.root / ".env"
        self.env_file.write_text("POSTGRES_PASSWORD=test-secret\n", encoding="utf-8")
        self.archive = self.root / "input.dump"
        self.archive.write_bytes(b"mock custom-format archive")
        self.log = self.root / "docker.jsonl"

        self.env = os.environ.copy()
        self.env.update({
            "PATH": f"{self.bin_dir}:{self.env.get('PATH', '')}",
            "ENV_FILE": str(self.env_file),
            "FILE": str(self.archive),
            "DB_NAME": "targetdb",
            "DB_USER": "ktm_bus",
            "DB_CONTAINER": "mockdb",
            "MOCK_DOCKER_LOG": str(self.log),
            "MOCK_RESTORE_SQL": str(self.root / "restore.sql"),
        })

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_restore(self, **overrides: str) -> subprocess.CompletedProcess[str]:
        env = self.env.copy()
        env.update(overrides)
        return subprocess.run(
            ["bash", str(SCRIPT)],
            check=False,
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
        )

    def commands(self) -> list[list[str]]:
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]

    @staticmethod
    def command_dbname(command: list[str]) -> str | None:
        try:
            return command[command.index("--dbname") + 1]
        except (ValueError, IndexError):
            return None

    def test_valid_restore_verifies_archive_before_touching_target(self) -> None:
        result = self.run_restore()
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = self.commands()

        verification_restore = next(
            i for i, cmd in enumerate(commands)
            if "pg_restore" in cmd and (self.command_dbname(cmd) or "").find("_restore_verify_") >= 0
        )
        target_restore = next(
            i for i, cmd in enumerate(commands)
            if "psql" in cmd and self.command_dbname(cmd) == "targetdb" and "--single-transaction" in cmd
        )
        self.assertLess(verification_restore, target_restore)
        self.assertIn("--single-transaction", commands[verification_restore])
        self.assertIn("--single-transaction", commands[target_restore])
        self.assertIn("ktm_bus_maintenance", commands[verification_restore])
        self.assertIn("ktm_bus_maintenance", commands[target_restore])
        self.assertTrue(any("createdb" in cmd and "ktm_bus_maintenance" in cmd for cmd in commands))
        self.assertTrue(any("dropdb" in cmd and "ktm_bus_maintenance" in cmd for cmd in commands))
        serialized = json.dumps(commands)
        sql = (self.root / "restore.sql").read_text(encoding="utf-8")
        self.assertIn("DO $restore_owner$", sql)
        self.assertIn("deptype = 'e'", sql, "extension members must remain with the extension owner")
        self.assertIn("ALTER TABLE", sql, "application table ownership must be transferred")
        self.assertIn("ALTER SEQUENCE", sql, "application sequence ownership must be transferred")
        self.assertNotIn("REASSIGN OWNED", sql, "blanket reassignment is unsafe for PostGIS extension members")
        self.assertNotIn("test-secret", serialized, "database password must not reach Docker CLI arguments")
        self.assertFalse(any(
            "-e" in cmd and any(value.startswith("PGPASSWORD=") for value in cmd)
            for cmd in commands
        ), "password must be sourced inside the database container, not passed to docker exec -e")

    def test_invalid_database_name_is_rejected_before_docker_is_called(self) -> None:
        result = self.run_restore(DB_NAME="target'; DROP DATABASE targetdb; --")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("simple PostgreSQL identifier", result.stderr)
        self.assertEqual(self.commands(), [])

    def test_target_inspection_error_fails_closed(self) -> None:
        result = self.run_restore(MOCK_TARGET_INSPECT_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not inspect target database", result.stderr)
        self.assertFalse(any("createdb" in cmd for cmd in self.commands()))
        self.assertFalse(any("pg_restore" in cmd and self.command_dbname(cmd) == "targetdb" for cmd in self.commands()))

    def test_failed_full_archive_verification_never_restores_to_target(self) -> None:
        result = self.run_restore(MOCK_VERIFY_RESTORE_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("failed a full restore", result.stderr)
        commands = self.commands()
        self.assertTrue(any("dropdb" in cmd for cmd in commands), "temporary DB should be cleaned up")
        self.assertFalse(any("pg_restore" in cmd and self.command_dbname(cmd) == "targetdb" for cmd in commands))

    def test_target_restore_and_ownership_transfer_roll_back_as_one_transaction(self) -> None:
        result = self.run_restore(MOCK_TARGET_SQL_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("restore or application-object ownership transfer failed", result.stderr)
        commands = self.commands()
        self.assertTrue(any(
            "psql" in cmd and self.command_dbname(cmd) == "targetdb" and "--single-transaction" in cmd
            for cmd in commands
        ))

    def test_nonempty_target_is_refused_before_verification_or_restore(self) -> None:
        result = self.run_restore(MOCK_TARGET_ROWS="3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Refusing to restore over it", result.stderr)
        commands = self.commands()
        self.assertFalse(any("createdb" in cmd for cmd in commands))
        self.assertFalse(any("pg_restore" in cmd and self.command_dbname(cmd) == "targetdb" for cmd in commands))

    def test_dry_run_lists_archive_without_creating_a_database(self) -> None:
        result = subprocess.run(
            ["bash", str(SCRIPT), "--dry-run"],
            check=False,
            capture_output=True,
            text=True,
            env=self.env,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("TABLE public stops", result.stdout)
        self.assertFalse(any("createdb" in cmd for cmd in self.commands()))
        self.assertFalse(any("dropdb" in cmd for cmd in self.commands()))

    def test_unreadable_archive_toc_fails_without_creating_a_database(self) -> None:
        result = self.run_restore(MOCK_LIST_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("table-of-contents validation failed", result.stderr)
        self.assertFalse(any("createdb" in cmd for cmd in self.commands()))


if __name__ == "__main__":
    unittest.main()
