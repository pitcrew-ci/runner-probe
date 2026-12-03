#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Validate the structure of a runner-probe JSON file."""

import json
import sys

SCHEMA = "pitcrew.runner-probe/v1"

# Every section key from the README table.
SECTIONS = (
    "meta",
    "timing",
    "os",
    "cpu",
    "memory",
    "cgroup",
    "disk",
    "disk_test",
    "tmpfs",
    "network",
    "net_latency",
    "virt",
    "runner",
    "gpu",
    "containers",
    "toolchains",
    "toolcache",
    "packages",
    "clock",
    "env",
    "probe",
)


def fail(msg):
    """Print an error message without probe values and exit non-zero."""
    print(f"check_json.py: {msg}", file=sys.stderr)
    return 1


def main():
    if len(sys.argv) != 2:
        return fail("usage: check_json.py FILE")

    try:
        with open(sys.argv[1], encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return fail("input is not readable valid JSON")

    if not isinstance(data, dict):
        return fail("top-level JSON value is not an object")

    if data.get("schema") != SCHEMA:
        return fail("unexpected schema key")

    for section in SECTIONS:
        if section not in data:
            return fail(f"missing section: {section}")
        val = data[section]
        if val is not None and not isinstance(val, dict):
            return fail(f"section is not an object or null: {section}")

    probe = data.get("probe")
    if not isinstance(probe, dict):
        return fail("probe section is not an object")

    # probe.sh writes probe.errors as a section-to-message object; also accept a list.
    if "errors" not in probe or not isinstance(probe["errors"], (dict, list)):
        return fail("probe.errors is missing or has wrong type")

    return 0


if __name__ == "__main__":
    sys.exit(main())
