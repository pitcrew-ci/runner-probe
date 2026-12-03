#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""compare.py: merge runner-probe JSON files into one comparison table.

Usage: compare.py [--jobs JOBS.jsonl] [--csv] [--all] FILE.json...

The table has one column for each JSON file and one row for each item.
--jobs reads the GitHub jobs of the run (one JSON object on each line, as
"gh api .../jobs --jq '.jobs[] | tojson'" gives them). Then the table
also has the queue time and the time from the job start to the first
step. --all adds a row for each leaf value of the JSON files. --csv
writes CSV instead of Markdown.

The script uses the Python standard library only.
"""

import argparse
import csv
import json
import sys
from datetime import datetime


def get(d, path):
    """Return the value at a dotted path, or None."""
    for part in path.split("."):
        if isinstance(d, dict) and part in d:
            d = d[part]
        else:
            return None
    return d


def first(items, key, value):
    """Return the first dict in a list where key == value."""
    for it in items or []:
        if isinstance(it, dict) and it.get(key) == value:
            return it
    return None


def ts(s):
    """Parse an ISO 8601 time of the GitHub API."""
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None


def secs(a, b):
    """Return b - a in seconds, or None."""
    if a is None or b is None:
        return None
    return round((b - a).total_seconds())


def job_timing(p, jobs):
    """Find the GitHub job of a probe and return its times."""
    if not jobs:
        return {}
    cid = get(p, "meta.check_run_id")
    name = get(p, "meta.runner_name")
    job = None
    for j in jobs:
        if cid and j.get("id") == cid:
            job = j
            break
    if job is None and name:
        for j in jobs:
            if j.get("runner_name") == name:
                job = j
                break
    if job is None:
        return {}
    created, started = ts(job.get("created_at")), ts(job.get("started_at"))
    steps = job.get("steps") or []
    setup = first(steps, "name", "Set up job")
    # The first step after "Set up job" is the first step of the workflow.
    user_steps = [s for s in steps if s.get("name") != "Set up job" and s.get("started_at")]
    first_step = ts(user_steps[0]["started_at"]) if user_steps else None
    return {
        "job_id": job.get("id"),
        "runner_group": job.get("runner_group_name"),
        "queue_s": secs(created, started),
        "setup_job_s": secs(ts(setup.get("started_at")), ts(setup.get("completed_at"))) if setup else None,
        "start_to_first_step_s": secs(started, first_step),
        "job_total_s": secs(started, ts(job.get("completed_at"))),
    }


def latency(p, host, key):
    for t in get(p, "net_latency.targets") or []:
        if host in (t.get("url") or ""):
            return t.get(key)
    return None


def disk(p, mount, key):
    f = first(get(p, "disk.filesystems"), "mount", mount)
    return f.get(key) if f else None


def tmpfs(p, mount):
    f = first(get(p, "tmpfs.mounts"), "mount", mount)
    return f.get("size_mb") if f else None


def block_models(p):
    out = []
    for b in get(p, "disk.block_devices") or []:
        if b.get("size_mb"):
            out.append("%s %dG %s" % (b.get("name"), b["size_mb"] // 1024, b.get("model") or ""))
    return "; ".join(x.strip() for x in out[:4])


def platform_env(p):
    """Return the variable names that GitHub-hosted runners do not set.

    They often show the platform (for example a *_RUNNER_* name)."""
    common = (
        "GITHUB_", "RUNNER_", "ACTIONS_", "INPUT_", "STATE_", "JAVA_HOME", "ANDROID_", "GOROOT", "LC_",
        "XDG_", "DOTNET_", "CHROME", "EDGE", "GECKO", "SELENIUM", "PIPX_", "CONDA", "VCPKG", "NVM_",
        "POWERSHELL_", "AZURE_", "BOOTSTRAP_", "LEIN_", "ImageOS", "ImageVersion", "SWIFT_", "HOMEBREW_",
    )
    plain = {"CI", "HOME", "PATH", "SHELL", "USER", "LANG", "PWD", "OLDPWD", "SHLVL", "TERM", "TZ", "LOGNAME",
             "HOSTNAME", "DEBIAN_FRONTEND", "AGENT_TOOLSDIRECTORY", "ACCEPT_EULA", "GRADLE_HOME", "M2_HOME",
             "ANT_HOME", "SGX_AESM_ADDR", "INVOCATION_ID", "JOURNAL_STREAM", "SYSTEMD_EXEC_PID", "MEMORY_PRESSURE_WATCH",
             "MEMORY_PRESSURE_WRITE", "NODE_OPTIONS", "_", "GHCUP_INSTALL_BASE_PREFIX", "ENABLE_RUNNER_TRACING",
             "RUNNER_TRACKING_ID", "PERFLOG_LOCATION_SETTING", "XCODE_15_DEVELOPER_DIR", "DOCKER_CONFIG"}
    names = get(p, "env.names") or []
    return " ".join(n for n in names if n not in plain and not n.startswith(common))[:300]


def tools(p, name):
    v = get(p, "toolchains." + name)
    if not v:
        return None
    for prefix in ("go version ", "Python ", "openjdk version ", "rustc ", "git version "):
        if v.startswith(prefix):
            v = v[len(prefix):]
    return v[:40]


def word(s, i):
    """Return word i of a string, or None."""
    parts = (s or "").split()
    return parts[i] if len(parts) > i else None


def errors(p):
    e = get(p, "probe.errors") or {}
    return ", ".join("%s: %s" % kv for kv in e.items())[:200] or None


ROWS = [
    ("Platform", lambda p, j: get(p, "meta.platform")),
    ("Label", lambda p, j: get(p, "meta.label")),
    ("Probe time (UTC)", lambda p, j: get(p, "meta.start_utc")),
    ("Runner environment", lambda p, j: get(p, "meta.runner_environment")),
    ("Image", lambda p, j: " ".join(x for x in (get(p, "meta.image_os"), get(p, "meta.image_version")) if x) or None),
    ("OS", lambda p, j: get(p, "os.pretty_name") or get(p, "os.id")),
    ("Kernel", lambda p, j: get(p, "os.kernel_release")),
    ("Arch", lambda p, j: get(p, "os.machine")),
    ("Uptime at start (s)", lambda p, j: get(p, "os.uptime_s")),
    ("Queue (s, API)", lambda p, j: j.get("queue_s")),
    ("Set up job (s, API)", lambda p, j: j.get("setup_job_s")),
    ("Job start to first step (s, API)", lambda p, j: j.get("start_to_first_step_s")),
    ("Boot to runner listener (ms)", lambda p, j: get(p, "timing.boot_to_listener_ms")),
    ("Worker start to first step (ms)", lambda p, j: get(p, "timing.worker_to_first_step_ms")),
    ("CPU model", lambda p, j: get(p, "cpu.model")),
    ("nproc", lambda p, j: get(p, "cpu.nproc")),
    ("Cores x threads", lambda p, j: "%s x %s" % (get(p, "cpu.lscpu_core_s_per_socket"), get(p, "cpu.lscpu_thread_s_per_core"))
     if get(p, "cpu.lscpu_core_s_per_socket") else None),
    ("ISA level", lambda p, j: get(p, "cpu.isa_level")),
    ("AVX-512", lambda p, j: get(p, "cpu.has_avx512f")),
    ("Hypervisor (lscpu)", lambda p, j: get(p, "cpu.lscpu_hypervisor_vendor")),
    ("CPU steal % (1 s)", lambda p, j: get(p, "cpu.steal_pct_1s")),
    ("cgroup", lambda p, j: get(p, "cgroup.version")),
    ("cgroup CPU limit", lambda p, j: get(p, "cgroup.effective_cpus")),
    ("cgroup memory limit (MiB)", lambda p, j: get(p, "cgroup.effective_memory_mb")),
    ("Memory (MiB)", lambda p, j: get(p, "memory.total_mb")),
    ("Swap (MiB)", lambda p, j: get(p, "memory.swap_total_mb")),
    ("Disk / type", lambda p, j: disk(p, "/", "fstype")),
    ("Disk / size (MiB)", lambda p, j: disk(p, "/", "size_mb")),
    ("Disk / free (MiB)", lambda p, j: disk(p, "/", "avail_mb")),
    ("Block devices", lambda p, j: block_models(p)),
    ("Disk test dir type", lambda p, j: get(p, "disk_test.fstype")),
    ("Disk write (MiB/s)", lambda p, j: get(p, "disk_test.write_mibps")),
    ("Disk read (MiB/s)", lambda p, j: get(p, "disk_test.read_mibps")),
    ("Disk read mode", lambda p, j: get(p, "disk_test.read_mode")),
    ("fio 4k randread IOPS", lambda p, j: get(p, "disk_test.fio_randread_4k_iops")),
    ("fio 4k randwrite IOPS", lambda p, j: get(p, "disk_test.fio_randwrite_4k_iops")),
    ("/tmp type", lambda p, j: get(p, "tmpfs.tmp_fstype")),
    ("/dev/shm (MiB)", lambda p, j: tmpfs(p, "/dev/shm")),
    ("Default MTU", lambda p, j: get(p, "network.default_mtu")),
    ("IPv6 default route", lambda p, j: get(p, "network.ipv6_default_route")),
    ("DNS servers", lambda p, j: " ".join(get(p, "network.resolv_nameservers") or []) or None),
    ("Egress country / colo", lambda p, j: "%s / %s" % (get(p, "network.egress_country"), get(p, "network.egress_cf_colo"))
     if get(p, "network.egress_country") else None),
    ("github.com connect / TTFB (ms)", lambda p, j: "%s / %s" % (latency(p, "github.com", "connect_min_ms"), latency(p, "github.com", "ttfb_median_ms"))),
    ("ghcr.io connect / TTFB (ms)", lambda p, j: "%s / %s" % (latency(p, "ghcr.io", "connect_min_ms"), latency(p, "ghcr.io", "ttfb_median_ms"))),
    ("npm connect / TTFB (ms)", lambda p, j: "%s / %s" % (latency(p, "npmjs", "connect_min_ms"), latency(p, "npmjs", "ttfb_median_ms"))),
    ("pypi connect / TTFB (ms)", lambda p, j: "%s / %s" % (latency(p, "pypi", "connect_min_ms"), latency(p, "pypi", "ttfb_median_ms"))),
    ("Virtualization", lambda p, j: get(p, "virt.vm")),
    ("DMI vendor / product", lambda p, j: "%s / %s" % (get(p, "virt.dmi_sys_vendor"), get(p, "virt.dmi_product_name"))),
    ("/dev/kvm usable", lambda p, j: get(p, "virt.dev_kvm_rw")),
    ("GPU", lambda p, j: get(p, "gpu.nvidia_smi") or ("; ".join(get(p, "gpu.pci") or []) or None)),
    ("Runner version", lambda p, j: get(p, "runner.version")),
    ("User (uid)", lambda p, j: "%s (%s)" % (get(p, "runner.user"), get(p, "runner.uid"))),
    ("sudo", lambda p, j: get(p, "runner.sudo")),
    ("Runner config file / ephemeral", lambda p, j: "%s / %s" % (get(p, "runner.config_file"), get(p, "runner.ephemeral"))),
    ("Worker logs in _diag", lambda p, j: get(p, "runner.diag_worker_logs")),
    ("Other workspaces", lambda p, j: get(p, "runner.other_workspaces")),
    ("Docker server", lambda p, j: get(p, "containers.docker_server")),
    ("Docker storage driver", lambda p, j: get(p, "containers.storage_driver")),
    ("Docker images", lambda p, j: get(p, "containers.images")),
    ("Docker mirrors", lambda p, j: get(p, "containers.mirrors")),
    ("buildx", lambda p, j: word(get(p, "containers.buildx"), 1)),
    ("podman", lambda p, j: get(p, "containers.podman")),
    ("node", lambda p, j: tools(p, "node")),
    ("python3", lambda p, j: tools(p, "python3")),
    ("go", lambda p, j: tools(p, "go")),
    ("java", lambda p, j: tools(p, "java")),
    ("rustc", lambda p, j: tools(p, "rustc")),
    ("Tool cache (MiB)", lambda p, j: get(p, "toolcache.size_mb")),
    ("Tool cache tools", lambda p, j: len(get(p, "toolcache.tools") or []) or None),
    ("Packages (dpkg)", lambda p, j: get(p, "packages.dpkg")),
    ("APT mirrors", lambda p, j: " ".join(get(p, "packages.apt_hosts") or []) or None),
    ("Clock source / NTP", lambda p, j: "%s / %s" % (get(p, "clock.clocksource"), get(p, "clock.ntp_synchronized"))),
    ("Cache service (node step)", lambda p, j: get(p, "env.actions_info_from_node")),
    ("Platform env names", lambda p, j: platform_env(p) or None),
    ("Probe total (ms)", lambda p, j: get(p, "probe.total_ms")),
    ("Probe errors", lambda p, j: errors(p)),
]


def leaves(d, prefix=""):
    """Yield (path, value) for each scalar leaf. Lists are joined."""
    if isinstance(d, dict):
        for k, v in d.items():
            yield from leaves(v, prefix + k + ".")
    elif isinstance(d, list):
        if all(not isinstance(x, (dict, list)) for x in d):
            yield prefix[:-1], " ".join(str(x) for x in d)
        else:
            for i, x in enumerate(d):
                yield from leaves(x, "%s%d." % (prefix, i))
    else:
        yield prefix[:-1], d


def fmt(v):
    if v is None:
        return ""
    if v is True:
        return "yes"
    if v is False:
        return "no"
    s = str(v)
    return "" if s in ("None", "None / None", "None (None)", "None x None") else s


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("files", nargs="+")
    ap.add_argument("--jobs")
    ap.add_argument("--csv", action="store_true")
    ap.add_argument("--all", action="store_true")
    a = ap.parse_args()

    probes = []
    for f in a.files:
        try:
            with open(f, encoding="utf-8") as fh:
                probes.append(json.load(fh))
        except (OSError, ValueError) as e:
            print("compare.py: skip %s: %s" % (f, e), file=sys.stderr)
    if not probes:
        print("compare.py: no probe files", file=sys.stderr)
        return 1
    jobs = []
    if a.jobs:
        with open(a.jobs, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if line:
                    jobs.append(json.loads(line))
    probes.sort(key=lambda p: (str(get(p, "meta.platform")), str(get(p, "meta.label"))))
    timing = [job_timing(p, jobs) for p in probes]

    rows = []
    for name, fn in ROWS:
        vals = []
        for p, j in zip(probes, timing):
            try:
                vals.append(fmt(fn(p, j)))
            except (TypeError, KeyError, IndexError, AttributeError):
                vals.append("")
        rows.append([name] + vals)
    if a.all:
        flat = [dict(leaves(p)) for p in probes]
        keys = sorted(set().union(*flat))
        for k in keys:
            rows.append([k] + [fmt(f.get(k)) for f in flat])

    head = ["Item"] + ["%s %s" % (get(p, "meta.platform") or "", get(p, "meta.label") or "") for p in probes]
    if a.csv:
        w = csv.writer(sys.stdout)
        w.writerow(head)
        w.writerows(rows)
        return 0
    esc = lambda s: str(s).replace("|", "\\|").replace("\n", " ")
    print("| " + " | ".join(esc(h.strip()) for h in head) + " |")
    print("|" + " --- |" * len(head))
    for r in rows:
        print("| " + " | ".join(esc(x) for x in r) + " |")
    return 0


if __name__ == "__main__":
    sys.exit(main())
