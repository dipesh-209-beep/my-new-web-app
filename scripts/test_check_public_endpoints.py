#!/usr/bin/env python3
"""Unit tests for production hostname and CORS validation."""
from __future__ import annotations

import unittest

from check_public_endpoints import validate


class PublicEndpointValidationTests(unittest.TestCase):
    def test_accepts_public_hostname_and_multiple_https_origins(self) -> None:
        self.assertEqual(
            validate(
                "api.kathmandu-transit.org",
                "https://app.kathmandu-transit.org,https://admin.kathmandu-transit.org:8443",
            ),
            [],
        )

    def test_rejects_placeholder_or_reserved_public_hostname(self) -> None:
        for host in ("change_me_to_your_hostname", "localhost", "192.0.2.10", "api.example.test"):
            with self.subTest(host=host):
                self.assertTrue(validate(host, "https://app.kathmandu-transit.org"))

    def test_rejects_non_https_or_path_based_origins(self) -> None:
        for origin in ("http://app.kathmandu-transit.org", "https://app.kathmandu-transit.org/", "https://app.kathmandu-transit.org/admin"):
            with self.subTest(origin=origin):
                self.assertTrue(validate("api.kathmandu-transit.org", origin))

    def test_rejects_malformed_port(self) -> None:
        self.assertTrue(validate("api.kathmandu-transit.org", "https://app.kathmandu-transit.org:invalid"))
        self.assertTrue(validate("api.kathmandu-transit.org", "https://app.kathmandu-transit.org:70000"))

    def test_rejects_private_and_loopback_ip_origins(self) -> None:
        for origin in ("https://192.168.1.10", "https://127.0.0.1", "https://[::1]"):
            with self.subTest(origin=origin):
                self.assertTrue(validate("api.kathmandu-transit.org", origin))

    def test_rejects_reserved_test_origins(self) -> None:
        self.assertTrue(validate("api.kathmandu-transit.org", "https://app.example.test"))


    def test_rejects_wildcard_and_single_label_cors_hosts(self) -> None:
        for origin in ("https://*.kathmandu-transit.org", "https://intranet"):
            with self.subTest(origin=origin):
                self.assertTrue(validate("api.kathmandu-transit.org", origin))

if __name__ == "__main__":
    unittest.main()
