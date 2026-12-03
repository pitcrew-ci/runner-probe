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
    "macos",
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

# Keys of the macos section. The section is {} on other systems.
MACOS_KEYS = (
    "sip_status",
    "spotlight_root",
    "memory_pressure_level",
    "page_size",
    "pages_free",
    "pages_active",
    "pages_inactive",
    "pages_wired",
    "pages_compressed",
    "pageins",
    "pageouts",
    "swapins",
    "swapouts",
    "mem_available_mb",
    "rosetta_translated",
    "rosetta_installed",
    "root_fs_personality",
    "root_solid_state",
    "root_virtual",
    "root_block_size",
    "root_encrypted",
    "ram_disks",
    "softwareupdate_auto_check",
    "timemachine_auto_backup",
    "brew_prefix_kind",
    "brew_version",
    "xcode_version",
    "hw_model",
    "perflevel0_cpus",
    "perflevel1_cpus",
    "cachelinesize",
    "l2cachesize",
)

# Required doctor keys: (section, key, type_name). Value may be null.
DOCTOR_KEYS = (
    ("memory", "thp", "str"),
    ("memory", "thp_defrag", "str"),
    ("memory", "dirty_ratio", "num"),
    ("memory", "dirty_background_ratio", "num"),
    ("memory", "dirty_expire_centisecs", "num"),
    ("memory", "dirty_writeback_centisecs", "num"),
    ("disk", "root_mount_options", "str"),
    ("cgroup", "psi_cpu_some_avg10", "num"),
    ("cgroup", "psi_io_some_avg10", "num"),
    ("cgroup", "psi_memory_some_avg10", "num"),
    ("containers", "docker_log_driver", "str"),
    # Type "bool": the key is true or false when daemon.json sets it, else null.
    ("containers", "docker_userland_proxy", "bool"),
    ("network", "resolv_ndots", "num"),
    ("packages", "apt_timers_active", "str_list"),
)


def fail(msg):
    """Print an error message without probe values and exit non-zero."""
    print(f"check_json.py: {msg}", file=sys.stderr)
    return 1


def check_type(val, kind):
    """Return True when val is None or matches kind."""
    if val is None:
        return True
    if kind == "str":
        return isinstance(val, str)
    if kind == "num":
        return isinstance(val, (int, float)) and not isinstance(val, bool)
    if kind == "bool":
        return isinstance(val, bool)
    if kind == "str_list":
        return isinstance(val, list) and all(isinstance(x, str) for x in val)
    return False


def check_macos(data, allow_skipped, errors):
    """Return an error text for the macos section, or None."""
    sec = data.get("macos")
    meta = data.get("meta")
    kind = meta.get("os_kind") if isinstance(meta, dict) else None
    if allow_skipped and sec == {"error": True} and isinstance(errors, dict) and "macos" in errors:
        return None
    if kind != "macos":
        return None if sec == {} else "macos section is not empty on a system that is not macOS"
    if not isinstance(sec, dict):
        return "macos section is not an object"
    for key in MACOS_KEYS:
        if key not in sec:
            return f"missing key: macos.{key}"
    for key in ("sip_status", "spotlight_root"):
        if sec[key] not in ("enabled", "disabled", "unknown"):
            return f"unexpected value: macos.{key}"
    if sec["brew_prefix_kind"] not in ("opt_homebrew", "usr_local", "other", "none"):
        return "unexpected value: macos.brew_prefix_kind"
    return None


def main():
    args = sys.argv[1:]
    # --allow-skipped: the run used a small --budget, so sections may be skipped.
    allow_skipped = "--allow-skipped" in args
    args = [a for a in args if a != "--allow-skipped"]
    if len(args) != 1:
        return fail("usage: check_json.py [--allow-skipped] FILE")

    try:
        with open(args[0], encoding="utf-8") as fh:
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
    errors = probe.get("errors")
    if "errors" not in probe or not isinstance(errors, (dict, list)):
        return fail("probe.errors is missing or has wrong type")

    for section, key, kind in DOCTOR_KEYS:
        sec_obj = data.get(section)
        # Allow a section that timed out or was skipped under a tight budget.
        if (
            allow_skipped
            and isinstance(sec_obj, dict)
            and sec_obj == {"error": True}
            and isinstance(errors, dict)
            and section in errors
        ):
            continue
        if not isinstance(sec_obj, dict):
            return fail(f"section is not an object: {section}")
        if key not in sec_obj:
            return fail(f"missing key: {section}.{key}")
        if not check_type(sec_obj[key], kind):
            return fail(f"wrong type for key: {section}.{key}")

    if not allow_skipped and errors:
        return fail("probe.errors is not empty")

    msg = check_macos(data, allow_skipped, errors)
    if msg:
        return fail(msg)

    opts = data["disk"].get("root_mount_options")
    if isinstance(opts, str) and "/" in opts:
        return fail("disk.root_mount_options holds a path")

    return 0


if __name__ == "__main__":
    sys.exit(main())
