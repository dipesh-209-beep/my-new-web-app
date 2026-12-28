"""Regression tests for production-safe initial data import semantics."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import import_data


class FakeCursor:
    def __init__(self, nonempty: bool = False) -> None:
        self.result: tuple[object, ...] = (0,)
        self.nonempty = nonempty
        self.copy_calls = 0

    def __enter__(self) -> "FakeCursor":
        return self

    def __exit__(self, exc_type, exc, traceback) -> bool:
        return False

    def execute(self, sql: str, params=None) -> None:
        if "SELECT EXISTS" in sql:
            self.result = (self.nonempty,)
        elif "stops WHERE geom IS NULL" in sql:
            self.result = (1,)  # Inject a post-COPY validation failure.
        else:
            self.result = (0,)

    def copy_expert(self, sql: str, file_obj) -> None:
        self.copy_calls += 1
        file_obj.read()

    def fetchone(self) -> tuple[object, ...]:
        return self.result


class FakeConnection:
    def __init__(self) -> None:
        self.cursor_instance = FakeCursor()
        self.committed = False
        self.rollback_count = 0
        self.closed = False

    def __enter__(self) -> "FakeConnection":
        return self

    def __exit__(self, exc_type, exc, traceback) -> bool:
        if exc_type is None:
            self.committed = True
        else:
            self.rollback()
        return False

    def cursor(self) -> FakeCursor:
        return self.cursor_instance

    def rollback(self) -> None:
        self.rollback_count += 1

    def close(self) -> None:
        self.closed = True


class ImportTransactionTests(unittest.TestCase):
    def test_failed_sanity_check_rolls_back_instead_of_committing_rows(self) -> None:
        connection = FakeConnection()
        with tempfile.TemporaryDirectory() as tmp:
            processed = Path(tmp)
            for _, _, filename in import_data.TABLES:
                (processed / filename).write_text("header\n", encoding="utf-8")

            argv = [
                "import_data.py",
                "--database-url", "postgresql://test",
                "--processed-dir", str(processed),
                "--only-if-empty",
            ]
            with (
                patch.object(sys, "argv", argv),
                patch.object(import_data.psycopg2, "connect", return_value=connection),
                self.assertRaisesRegex(RuntimeError, "transaction was rolled back"),
            ):
                import_data.main()

        self.assertFalse(connection.committed)
        self.assertGreater(connection.rollback_count, 0)

    def test_nonempty_target_tables_abort_before_any_copy(self) -> None:
        connection = FakeConnection()
        connection.cursor_instance.nonempty = True
        with tempfile.TemporaryDirectory() as tmp:
            processed = Path(tmp)
            for _, _, filename in import_data.TABLES:
                (processed / filename).write_text("header\\n", encoding="utf-8")

            argv = [
                "import_data.py",
                "--database-url", "postgresql://test",
                "--processed-dir", str(processed),
                "--only-if-empty",
            ]
            with (
                patch.object(sys, "argv", argv),
                patch.object(import_data.psycopg2, "connect", return_value=connection),
                self.assertRaisesRegex(SystemExit, "Refusing initial-data import"),
            ):
                import_data.main()

        self.assertEqual(connection.cursor_instance.copy_calls, 0)
        self.assertFalse(connection.committed)
        self.assertGreater(connection.rollback_count, 0)
        self.assertTrue(connection.closed)


if __name__ == "__main__":
    unittest.main()
