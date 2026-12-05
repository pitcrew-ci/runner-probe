<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/brand/banner-dark.svg">
  <img src=".github/brand/banner.svg" alt="PitCrew runner-probe" width="100%">
</picture>

# runner-probe

runner-probe records the defaults and the hardware of a GitHub Actions
runner. The action in this repository runs it as one job on any
GitHub-hosted runner platform. Only the `runs-on` label changes between
platforms. It needs no secrets, and it sends no data. The output is one
JSON file and a short job summary, in a workflow artifact.

The CI tests of this repository run on GitHub-hosted runners only. The
script `probe.sh` needs only a POSIX sh, and `pit telemetry` runs it. The
action and the job summary use GitHub Actions features.

Use it to compare runner platforms: their CPU, memory, disks, network,
preinstalled tools, container tools and the time to the first step.
Documentation is at <https://pitcrew-ci.dev>.

Requires: a POSIX sh.

## Files

| File | Purpose |
| --- | --- |
| `probe.sh` | The probe. Requires: a POSIX sh (dash, busybox ash, bash, macOS `/bin/sh`) and POSIX tools. It needs no bash. It uses python3 or jq when one is present. |
| `action.yml` | A composite action: a node step for the cache service hosts, the probe, and the artifact upload. |
| `workflow.example.yml` | An example workflow: `workflow_dispatch`, a weekly cron, a matrix of `runs-on` labels, and a compare job. |
| `compare.py` | Merges several JSON files into one table (Markdown or CSV). Python standard library only. |

## Use

Add one step to a workflow job:

```yaml
- uses: pitcrew-ci/runner-probe@v0
  with:
    label: ubuntu-24.04
    platform: github
```

To compare several platforms in one run:

1. Copy `workflow.example.yml` to `.github/workflows/runner-probe.yml` in
   the test repository. The workflow calls `uses: pitcrew-ci/runner-probe@v0`.
2. Add one matrix entry for each platform and label:
   `{ platform: NAME, runs_on: LABEL }`.
3. Start the workflow from the Actions tab, or wait for the cron.
4. Read the job summary of the `compare` job. The artifact
   `probe-compare-aN` has `compare.md`, `compare.csv` (all values) and
   `jobs.jsonl` (the jobs API data).

The probe job has `continue-on-error: true`. A platform that fails does
not stop the table of the other platforms.

To run the probe without the action:

```sh
sh probe.sh --out "$RUNNER_TEMP/runner-probe" --label LABEL --platform NAME
```

Options: `--no-disk-test`, `--disk-mb N` (default 256, at most 2048),
`--no-net`, `--egress-geo`, `--budget SECONDS` (default 420), `--verbose`.
The script always exits 0. The last log line has no file path, because the
file name can hold the host name. `--verbose` (or `PROBE_VERBOSE=1`) adds
the path. The action reads the path from the step output `json`.

To compare files:

```bash
python3 compare.py [--jobs jobs.jsonl] [--csv] [--all] runner-probe-*.json
```

## Requirements and shells

Requires: a POSIX sh. The probe needs no bash. The tests run in CI with
these shells:

- dash (Ubuntu), `sh tests/run.sh` with `PROBE_SH=/usr/bin/dash`.
- busybox ash in `alpine:3.22` and `busybox:musl`, with no bash installed.
- the macOS `/bin/sh` (bash 3.2 in POSIX mode) and `/bin/bash` 3.2.
- bash 5 on Ubuntu.

The child processes of the sections use the shell of the parent. When
bash runs the script, they use bash. Otherwise they use the first `sh` in
`PATH`. Set `PROBE_SH` to a shell path to choose another shell.

The output has the same keys and values in all shells, with these
exceptions:

- `meta.bash_version` is `null` when the shell is not bash.
- `runner.shell` is the `SHELL` variable. Some shells set it, some do not.
- Without GNU `date` and without perl (for example on Alpine), the clock
  has a 1 s resolution, so `*_ms` values are multiples of 1000.

## Alpine and busybox

The probe runs on Alpine (musl, busybox) with the default `sh`.

- No package is required. The probe reads `/proc`, `/sys` and the busybox
  tools. The result has no error entry in this case. These optional
  packages add detail: `util-linux` (the `lscpu` fields of the cpu
  section), `python3` or `jq` (JSON checks), `perl` (a 1 ms clock).
- The tests run in `alpine:3.22` in CI (jobs `alpine-container` and
  `alpine-docker`, x64 and arm64). The container has no bash.
- In a GitHub container job on Alpine, JavaScript actions run on x64
  runners only. The local action of this repository is a composite action
  with JavaScript steps. On an arm64 runner, call `probe.sh` in a `run` step.

## What it collects

Each section runs in its own process with a time limit. A section that
fails or times out gets an entry in `probe.errors`. The other sections
are not affected. When the whole budget is used, the remaining sections
are skipped.

| Section | Values |
| --- | --- |
| `meta` | Platform and label, start time, `RUNNER_OS`, `RUNNER_ARCH`, `RUNNER_ENVIRONMENT`, `ImageOS`, `ImageVersion`, run ID, check run ID, the tools that the probe found. |
| `timing` | The first step time (from the workflow), the probe start, the boot time, the start of the `Runner.Listener` and `Runner.Worker` processes, and the differences. |
| `os` | Kernel, distribution, uptime at the probe start, PID 1, load, page size. |
| `cpu` | Model, vendor, `nproc`, online CPUs, `lscpu` sockets, cores, threads, caches, hypervisor, all flags, x86-64 ISA level, AVX2, AVX-512, AMX, SHA, VMX/SVM, SVE, CPU steal and busy share in a 1 s sample. |
| `memory` | Total, available, swap and swap devices, zswap, zram, transparent huge pages and defrag, dirty page sysctls, swappiness, overcommit. |
| `cgroup` | Version, path, `cpu.max`, `memory.max`, `memory.high`, `memory.swap.max`, `pids.max`, cpuset, and the tightest CPU and memory limit up to the root. cgroup v1 quota and limit. PSI `some` avg10 for CPU, IO and memory. |
| `disk` | The file systems of `/`, the workspace, `RUNNER_TEMP`, the tool cache, home, `/tmp`, `/var/lib/docker`, `/mnt` (type, size, free). Root mount options. Block devices from `/sys/block` (size, rotational, model, vendor, scheduler, driver). |
| `disk_test` | A dd write (O_DIRECT, else buffered and sync) and read (O_DIRECT, else buffered) of N MiB in `RUNNER_TEMP`. With fio: 4k random read and write IOPS, queue depth 32, 5 s each. |
| `tmpfs` | All tmpfs mounts and sizes, the type of `/tmp`, the size of `/dev/shm`. |
| `network` | Interfaces (MTU, state, speed, driver), default interface and MTU, IPv6 address and default route, DNS servers, search domains, options and `ndots`, `resolvectl dns`, proxy presence. Optional: egress country and Cloudflare location. |
| `net_latency` | 3 requests each to `github.com`, `ghcr.io`, `registry.npmjs.org`, `pypi.org`: HTTP code and version, IP family, first DNS time, lowest connect and TLS time, median TTFB and total. |
| `virt` | `systemd-detect-virt` (VM and container), DMI vendor, product, BIOS and board (no serial, no UUID), `/dev/kvm` and its access, the nested KVM parameter, container marker files, Xen. |
| `macos` | macOS only (`{}` on other systems). SIP and Spotlight state, memory pressure and `vm_stat` page counts, Rosetta, the root volume (file system, solid state, virtual, block size, FileVault), RAM disk count, Software Update and Time Machine settings, Homebrew prefix class and version, Xcode version, hardware model, performance-level CPU counts, cache sizes. It reads no host name, user name, volume name, UUID or serial number. |
| `runner` | User, UID, groups, home, shell, umask, ulimits, sudo (`sudo -n true` only), runner directory and version, configuration file present (a JIT runner has none), the ephemeral flag, `_diag` log counts, other workspaces and cached actions (signs of reuse), `/tmp` entry count. |
| `gpu` | `lspci` display devices, `nvidia-smi` name, memory and driver, `/dev/nvidia0`, DRI render nodes. |
| `containers` | Docker client and server, storage driver, cgroup driver, root directory, log driver, userland proxy (`null` means that `daemon.json` does not set it, so Docker uses its default), images and containers, registry mirrors, security options, buildx, compose, podman, buildah, skopeo, containerd, runc, crun, nerdctl, qemu-img, binfmt QEMU handlers. |
| `toolchains` | The first version line of about 50 tools: node, npm, python, go, java, rustc, gcc, clang, dotnet, git, gh and others. Slow tools and tools that can download files (gradle, bazel, az, aws, gcloud, kubectl) get their path only. |
| `toolcache` | The hosted tool cache directory, its tools and versions, its size (`du`, 30 s limit). |
| `packages` | dpkg, rpm or apk package count. APT mirror host names. Active APT and maintenance systemd units. |
| `clock` | Clock source, NTP synchronization, chrony reference, offset and stratum. |
| `env` | All variable names. Values of `GITHUB_*` variables. Values of an allowlist (`RUNNER_*` paths and names, `ImageOS`, `PATH`, `HOME` and similar). Names that can hold a secret. Presence of the cache service variables. The host names from the node step. |
| `probe` | Total time, redaction count, time of each section, errors. |

The cache service variables (`ACTIONS_CACHE_URL`, `ACTIONS_RESULTS_URL`)
are not in the environment of a `run` step. The action reads them in a
`actions/github-script` step and gives out only "set", "unset" and the
host names. A platform with its own cache service shows its own host
there.

The time from the job start to the first step comes from two places:

- The compare job reads the jobs API on a GitHub-hosted runner: queue
  time, the "Set up job" time, and the job start to the first step
  (1 s resolution).
- The probe reads the start of the `Runner.Worker` process and the time
  of the first workflow step (`PROBE_JOB_T0_MS`) on the runner (1 ms
  resolution, Linux only).

## Output

The JSON file is `runner-probe-PLATFORM-LABEL-aATTEMPT.json`. The schema
is `pitcrew.runner-probe/v1` (the `schema` key). The top-level keys are the
section names and `probe`. Each section is a flat object, with arrays for
lists. A value that the probe did not find is `null`. An incompatible
change of a key must change the schema version.

The summary is `runner-probe-PLATFORM-LABEL-aATTEMPT.md`. The probe also
appends it to `$GITHUB_STEP_SUMMARY`.

## Safety

The probe is safe to run on a third-party runner:

- It needs no secrets. The checkout uses `persist-credentials: false`.
- It sends no data. The only network requests are the latency checks and,
  with `egress-geo` only, one request to
  `https://www.cloudflare.com/cdn-cgi/trace`. Only the country and the
  Cloudflare location go to the output, not the IP address.
- It never reads a process command line or process environment, the
  kernel command line, the runner `.credentials` files, or a cloud
  metadata server. A JIT configuration of a runner can be in these
  places. It reads only the `ephemeral` flag of the runner `.runner` file.
- It prints the value of a variable only for `GITHUB_*` names and an
  allowlist. A name with TOKEN, SECRET, KEY, PASS, PWD, CRED, JIT, AUTH,
  COOKIE, PRIVATE, SESSION, SIGNATURE, CERT or SAS never gets its value in
  the output, also when it starts with `GITHUB_`.
- A last pass replaces the values of these variables (8 characters or
  more, not a file path) and the token patterns `ghp_`, `ghs_`, `gho_`,
  `ghu_`, `ghr_`, `github_pat_`, JWTs and AWS access key IDs with
  `[redacted]`. The `probe.redactions` key counts them.
- It writes only to the output directory and to one test file in
  `RUNNER_TEMP`, which it deletes.
- It runs the version commands in `/` with `GOTOOLCHAIN=local` and
  `COREPACK_ENABLE_NETWORK=0`, so that no toolchain download starts.

Before you publish values from an output file, examine them. The output
can contain host names, search domains and project names of the platform.

## Credits

None known beyond the tools that the probe calls.

## License

Apache-2.0. See [LICENSE](LICENSE).
