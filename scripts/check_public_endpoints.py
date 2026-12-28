#!/usr/bin/env python3
"""Validate production hostname and CORS-origin inputs without third-party deps."""
from __future__ import annotations

import argparse
import ipaddress
import re
from urllib.parse import urlsplit


def validate(public_host: str, raw_origins: str) -> list[str]:
    errors: list[str] = []
    host = public_host.strip()
    if not host or host.startswith(("change_me", "example.")) or host.lower() in {"localhost", "127.0.0.1"}:
        errors.append("PUBLIC_HOST must be the real public DNS hostname")
    else:
        try:
            host.encode("idna")
        except UnicodeError:
            errors.append("PUBLIC_HOST is not a valid internationalized hostname")
        if len(host) > 253 or any(
            not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
            for label in host.split(".")
        ):
            errors.append("PUBLIC_HOST must be a hostname only, without scheme, port, path or wildcard")
        try:
            ipaddress.ip_address(host)
        except ValueError:
            pass
        else:
            errors.append("PUBLIC_HOST must be a DNS hostname for this HTTP-01 certificate workflow")
        if len(host.split(".")) < 2:
            errors.append("PUBLIC_HOST must be a fully qualified public DNS hostname")
        if (
            host.lower() in {"example.com", "example.org", "example.net"}
            or host.lower().endswith(
                (".example", ".example.com", ".example.org", ".example.net", ".test", ".invalid", ".localhost", ".local")
            )
        ):
            errors.append("PUBLIC_HOST uses a reserved or non-public DNS suffix")

    origins = [item.strip() for item in raw_origins.split(",") if item.strip()]
    if not origins:
        errors.append("PUBLIC_CORS_ORIGINS must contain at least one exact HTTPS origin")
    for origin in origins:
        try:
            parsed = urlsplit(origin)
            port = parsed.port
        except ValueError:
            errors.append(f"Invalid production CORS origin {origin!r}; check its hostname and port")
            continue
        if (
            parsed.scheme != "https"
            or not parsed.hostname
            or parsed.path
            or parsed.query
            or parsed.fragment
            or parsed.username
            or parsed.password
        ):
            errors.append(f"Invalid production CORS origin {origin!r}; use an exact https://origin with no path")
            continue
        if port is not None and not 1 <= port <= 65535:
            errors.append(f"Production CORS origin has an invalid port: {origin!r}")
            continue
        hostname = parsed.hostname.lower()
        try:
            address = ipaddress.ip_address(hostname)
        except ValueError:
            address = None
        if address is None:
            labels = hostname.split(".")
            if len(labels) < 2 or any(
                not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                for label in labels
            ):
                errors.append(f"Production CORS origin must use a valid fully qualified DNS hostname: {origin!r}")
                continue
            if hostname in {"example.com", "example.org", "example.net"} or hostname.endswith(
                (".example", ".example.com", ".example.org", ".example.net", ".test", ".invalid", ".localhost", ".local")
            ):
                errors.append(f"Production CORS origin uses a reserved hostname: {origin!r}")
                continue
        elif (
            address.is_private
            or address.is_loopback
            or address.is_link_local
            or address.is_unspecified
        ):
            errors.append(f"Production CORS origin must not use a private or loopback IP: {origin!r}")
            continue
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("public_host")
    parser.add_argument("cors_origins")
    args = parser.parse_args()
    errors = validate(args.public_host, args.cors_origins)
    if errors:
        for error in errors:
            print(f"ERROR: {error}")
        return 1
    print("hostname and HTTPS CORS origins look structurally valid")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
