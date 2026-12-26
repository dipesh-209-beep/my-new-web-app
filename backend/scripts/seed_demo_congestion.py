"""Deprecated congestion demo seeder.

This command intentionally performs no database writes.

The previous implementation generated synthetic durations from an
unverified severity table and wrote them through the same aggregate upsert
used for OSRM-derived route-search values. That made synthetic, OSRM-derived
and supposedly organic values indistinguishable in the database. The
congestion data audit has also disabled congestion-aware route ranking.

Do not restore this seeder until demo values have a separate storage model
and explicit provenance that cannot contaminate operational statistics.
"""

def main() -> None:
    raise SystemExit(
        "Disabled: synthetic congestion values must not be written to "
        "segment_congestion_stats. See docs/congestion-demo.md for the "
        "current safety status."
    )


if __name__ == "__main__":
    main()
