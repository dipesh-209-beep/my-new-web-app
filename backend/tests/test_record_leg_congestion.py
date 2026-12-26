"""Regression guard for the retired route-search congestion recorder."""

def test_route_search_congestion_recorder_has_been_removed():
    from app.api import routing

    assert not hasattr(routing, "_record_leg_congestion")
