#!/usr/bin/env python3
"""Regression checks for the Makefile backend-test target's side effects.

The backend suite is supposed to use a disposable application database and a
separate test Redis. Starting tests must not provision, elevate, or otherwise
change PostgreSQL roles as a side effect.
"""
from __future__ import annotations

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MAKEFILE = ROOT / "Makefile"


def target_recipe(makefile_text: str, target: str) -> str:
    """Return one Make target's recipe, including tab-indented continuations."""
    lines = makefile_text.splitlines()
    header = f"{target}:"
    starts = [index for index, line in enumerate(lines) if line.startswith(header)]
    if len(starts) != 1:
        raise AssertionError(f"expected exactly one {target!r} target, found {len(starts)}")

    recipe: list[str] = []
    for line in lines[starts[0] + 1 :]:
        if line.startswith("\t"):
            recipe.append(line[1:])
            continue
        if not line.strip() and recipe:
            break
        if line and not line.startswith("#"):
            break
    if not recipe:
        raise AssertionError(f"target {target!r} has no recipe")
    return "\n".join(recipe)


def main() -> int:
    recipe = target_recipe(MAKEFILE.read_text(encoding="utf-8"), "test-backend")

    forbidden_sql = re.compile(
        r"\\b(?:ALTER|CREATE|DROP)\\s+(?:ROLE|USER)\\b|\\bSUPERUSER\\b",
        re.IGNORECASE,
    )
    match = forbidden_sql.search(recipe)
    if match:
        raise AssertionError(
            "test-backend must not provision or alter PostgreSQL roles; "
            f"found {match.group(0)!r}"
        )

    if "ktm_bus_maintenance" in recipe or "$(PROD_COMPOSE)" in recipe:
        raise AssertionError(
            "test-backend must not execute production Compose commands or "
            "touch the maintenance database role"
        )

    redis_check = recipe.find("scripts/check_test_redis.py --ping")
    pytest_run = recipe.find("-m pytest")
    if redis_check < 0 or pytest_run < 0 or redis_check > pytest_run:
        raise AssertionError(
            "test-backend must verify the dedicated test Redis before starting pytest"
        )

    if "ktm_bus_route_finder" not in recipe:
        raise AssertionError(
            "test-backend must retain the guard against the development dataset database"
        )

    print("Makefile test-backend safety checks passed: no database-role mutation or production Compose access")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
