#!/usr/bin/env python3
"""Unit tests for production hostname and CORS validation."""
from __future__ import annotations

import socket
import unittest
from unittest.mock import patch

from check_public_endpoints import validate, validate_public_dns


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

    @patch("check_public_endpoints.socket.getaddrinfo")
    def test_public_dns_accepts_only_global_addresses(self, getaddrinfo) -> None:
        def public_answers(hostname, port, **kwargs):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("8.8.8.8", 0))]

        getaddrinfo.side_effect = public_answers
        self.assertEqual(
            validate_public_dns(
                "api.kathmandu-transit.org",
                "https://app.kathmandu-transit.org",
            ),
            [],
        )
        self.assertEqual(getaddrinfo.call_count, 2)

    @patch("check_public_endpoints.socket.getaddrinfo")
    def test_public_dns_rejects_private_and_unresolvable_names(self, getaddrinfo) -> None:
        def mixed_answers(hostname, port, **kwargs):
            if hostname == "api.kathmandu-transit.org":
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.0.0.5", 0))]
            raise socket.gaierror("name not found")

        getaddrinfo.side_effect = mixed_answers
        errors = validate_public_dns(
            "api.kathmandu-transit.org",
            "https://app.kathmandu-transit.org",
        )
        self.assertTrue(any("non-public address 10.0.0.5" in error for error in errors))
        self.assertTrue(any("DNS lookup failed" in error for error in errors))

if __name__ == "__main__":
    unittest.main()
