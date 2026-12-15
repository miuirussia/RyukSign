"""Resolve public release versions while keeping Apple's short version numeric."""

import json
import re
import sys


def parse_version(value):
    match = re.fullmatch(r"([0-9]+\.[0-9]+\.[0-9]+)(?:-r([1-9][0-9]*))?", value)
    if not match:
        raise ValueError("Expected a version like 4.3.2 or 4.3.2-r1")
    return match[1], int(match[2] or 0)


def parse_revision(value):
    if type(value) is int and 0 <= value <= 2**63 - 1:
        return value
    if isinstance(value, str) and re.fullmatch(r"0|[1-9][0-9]*", value) and int(value) <= 2**63 - 1:
        return int(value)
    raise ValueError("Self-update revision must be a nonnegative integer or canonical decimal string")


def project_version(settings):
    info = next(item["buildSettings"] for item in settings if item.get("target") == "RyukSign")
    base = info["MARKETING_VERSION"]
    if parse_version(base)[1] != 0:
        raise ValueError("MARKETING_VERSION must be a numeric three-part version")
    revision = parse_revision(info.get("RYUKSIGN_REVISION", "0"))
    return f"{base}-r{revision}" if revision else base


if __name__ == "__main__":
    try:
        version = sys.argv[1] if len(sys.argv) > 1 else project_version(json.load(sys.stdin))
        base, revision = parse_version(version)
    except (ValueError, KeyError, StopIteration) as error:
        raise SystemExit(str(error) or "Missing RyukSign build settings") from error
    print(f"version={version}\nbase={base}\nrevision={revision}\ntag=v{version}")
