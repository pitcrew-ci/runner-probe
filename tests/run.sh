#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run the runner-probe test cases.
#
# This script is POSIX sh. The shell that runs probe.sh is PROBE_SH (default:
# sh). Examples:
#   sh tests/run.sh
#   PROBE_SH=/bin/dash sh tests/run.sh
#   PROBE_SH=/bin/bash dash tests/run.sh
# "local" is not in POSIX. dash, busybox ash, bash and the macOS sh all have it.
# shellcheck disable=SC3043
set -u

# The shell under test, as an absolute path. The probe sections use it too.
PROBE_SH=$(command -v "${PROBE_SH:-sh}") || { echo "tests: shell not found" >&2; exit 2; }
export PROBE_SH

# On GitHub, GITHUB_RUN_ATTEMPT adds "-aN" to the output file name. Case e
# looks for a fixed file name. Remove the variable for all cases.
unset GITHUB_RUN_ATTEMPT

REPO=$(cd "$(dirname "$0")/.." && pwd)
PROBE="$REPO/probe.sh"
CHECK="$REPO/tests/check_json.py"

mkdir -p "$REPO/build"
WORK=$(mktemp -d "$REPO/build/test.XXXXXX")
cleanup() {
  rm -rf "$WORK"
  rmdir "$REPO/build" 2>/dev/null || true
}
trap cleanup EXIT

PASSED=0
FAILED=0
SKIPPED=0

pass() {
  echo "PASS: $1"
  PASSED=$((PASSED + 1))
}

fail() {
  echo "FAIL: $1 ($2)"
  FAILED=$((FAILED + 1))
}

skip() {
  echo "SKIP: $1 ($2)"
  SKIPPED=$((SKIPPED + 1))
}

# Validate one output directory: one JSON file, check_json.py exit 0, no leaked token.
verify_output() {
  local name="$1" out="$2" allow="${3:-}" json="" count f
  for f in "$out"/runner-probe-*.json; do
    [ -f "$f" ] || continue
    if [ -n "$json" ]; then
      fail "$name" "more than one JSON output file"
      return 1
    fi
    json=$f
  done
  if [ -z "$json" ] || [ ! -s "$json" ]; then
    fail "$name" "missing or empty JSON output"
    return 1
  fi
  if [ ! -f "$CHECK" ]; then
    fail "$name" "missing tests/check_json.py"
    return 1
  fi
  local msg
  if ! msg=$(python3 "$CHECK" ${allow:+"$allow"} "$json" 2>&1); then
    fail "$name" "check_json.py failed: $msg"
    return 1
  fi
  count=$(grep -c ghp_x "$json" || true)
  if [ "$count" -ne 0 ]; then
    fail "$name" "token leaked in JSON output"
    return 1
  fi
  for f in "$out"/runner-probe-*.md; do
    [ -f "$f" ] || continue
    count=$(grep -c ghp_x "$f" || true)
    if [ "$count" -ne 0 ]; then
      fail "$name" "token leaked in summary output"
      return 1
    fi
  done
  return 0
}

# Build a directory of symlinks to needed tools from /usr/bin and /bin,
# excluding python3 and jq.
make_restricted_bin() {
  local dst="$1" tool dir
  mkdir -p "$dst"
  for tool in \
    apk awk basename cat chronyc curl cut date dd df dirname \
    dpkg-query du getconf grep head id ls lscpu lspci mkdir mktemp mv \
    nproc pgrep printf ps readlink resolvectl rm rpm sed sh sleep sort \
    sudo sync systemctl systemd-detect-virt tail timedatectl timeout tr \
    true uname wc docker sysctl vm_stat; do
    for dir in /usr/bin /bin /usr/sbin /sbin; do
      if [ -x "$dir/$tool" ]; then
        ln -sf "$dir/$tool" "$dst/$tool"
        break
      fi
    done
  done
}

# Case (a): --no-disk-test --no-net
run_case_a() {
  local name="case a (--no-disk-test --no-net)"
  local out="$WORK/case-a"
  mkdir -p "$out"
  if ! FAKE_TOKEN=ghp_x "$PROBE_SH" "$PROBE" --out "$out" --label test-a --no-disk-test --no-net >"$out/probe.log" 2>&1; then
    fail "$name" "probe.sh exited non-zero"
    return
  fi
  if verify_output "$name" "$out"; then
    pass "$name"
  fi
}

# Case (b): --no-disk-test --no-net with PATH limited to tools without python3 or jq
run_case_b() {
  local name="case b (no python3 or jq)"
  local out="$WORK/case-b"
  local bin_dir="$WORK/bin-no-py-jq"
  mkdir -p "$out"
  make_restricted_bin "$bin_dir"
  if PATH="$bin_dir" command -v python3 >/dev/null 2>&1 || PATH="$bin_dir" command -v jq >/dev/null 2>&1; then
    fail "$name" "python3 or jq present in restricted PATH"
    return
  fi
  if ! env -u PYTHONHOME -u PYTHONPATH PATH="$bin_dir" FAKE_TOKEN=ghp_x \
    "$PROBE_SH" "$PROBE" --out "$out" --label test-b --no-disk-test --no-net >"$out/probe.log" 2>&1; then
    fail "$name" "probe.sh exited non-zero"
    return
  fi
  if verify_output "$name" "$out"; then
    pass "$name"
  fi
}

# Case (c): --budget 2
run_case_c() {
  local name="case c (--budget 2)"
  local out="$WORK/case-c"
  mkdir -p "$out"
  if ! FAKE_TOKEN=ghp_x "$PROBE_SH" "$PROBE" --out "$out" --label test-c --budget 2 >"$out/probe.log" 2>&1; then
    fail "$name" "probe.sh exited non-zero"
    return
  fi
  if verify_output "$name" "$out" --allow-skipped; then
    pass "$name"
  fi
}

# Case (d): case (a) inside images with busybox ash and no bash:
# alpine:3.22 and busybox:musl. The image has no bash. The test fails when it has.
run_case_d() {
  local image name out
  for image in alpine:3.22 busybox:musl; do
    name="case d ($image, no bash)"
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
      skip "$name" "docker is not available"
      continue
    fi
    if ! docker image inspect "$image" >/dev/null 2>&1; then
      if ! docker pull "$image" >/dev/null 2>&1; then
        skip "$name" "$image image is not available"
        continue
      fi
    fi
    out="$WORK/case-d-$(printf '%s' "$image" | tr -c 'A-Za-z0-9' '-')"
    mkdir -p "$out"
    if ! docker run --rm \
      -e FAKE_TOKEN=ghp_x \
      -v "$REPO:/r:ro" \
      -v "$out:/out" \
      "$image" sh -c '! command -v bash >/dev/null 2>&1 && sh /r/probe.sh --out /out --label test-d --disk-mb 8 --no-net' \
      >"$out/probe.log" 2>&1; then
      fail "$name" "docker run failed"
      continue
    fi
    # The root mount options must hold no path (overlay lowerdir and similar).
    if ! python3 -I -c 'import glob,json,sys
d=json.load(open(glob.glob(sys.argv[1]+"/runner-probe-*.json")[0]))
v=d["disk"].get("root_mount_options") or ""
sys.exit(1 if "/" in v or "lowerdir" in v else 0)' "$out"; then
      fail "$name" "disk.root_mount_options holds a path"
      continue
    fi
    # The clock has no GNU date and no perl here. It must use /proc/uptime
    # (10 ms). The disk test must have rates and no section error.
    if ! python3 -I -c 'import glob,json,sys
d=json.load(open(glob.glob(sys.argv[1]+"/runner-probe-*.json")[0]))
ok = d["meta"]["clock_resolution_ms"] in (1, 10)
ok = ok and not d["probe"]["errors"]
ok = ok and isinstance(d["disk_test"].get("write_mibps"), int)
sys.exit(0 if ok else 1)' "$out"; then
      fail "$name" "clock resolution, disk test rate or section error"
      continue
    fi
    if verify_output "$name" "$out"; then
      pass "$name"
    fi
  done
}

# Case (e): the log line has no path by default, and has the path with --verbose
run_case_e() {
  local name="case e (log path only with --verbose)"
  local out="$WORK/case-e"
  mkdir -p "$out"
  if ! "$PROBE_SH" "$PROBE" --out "$out" --label host-e-label --no-disk-test --no-net >"$out/quiet.log" 2>&1; then
    fail "$name" "probe.sh exited non-zero"
    return
  fi
  if grep -q -e "$out" -e "host-e-label" -e "runner-probe-.*json" "$out/quiet.log"; then
    fail "$name" "the default log holds the output path"
    return
  fi
  if ! grep -q '^runner-probe: done' "$out/quiet.log"; then
    fail "$name" "the default log has no final line"
    return
  fi
  if ! "$PROBE_SH" "$PROBE" --out "$out" --label host-e-label --no-disk-test --no-net --verbose >"$out/verbose.log" 2>&1; then
    fail "$name" "probe.sh --verbose exited non-zero"
    return
  fi
  if ! grep -q "runner-probe: $out/runner-probe-host-e-label.json" "$out/verbose.log"; then
    fail "$name" "--verbose does not print the path"
    return
  fi
  if ! PROBE_VERBOSE=1 "$PROBE_SH" "$PROBE" --out "$out" --label host-e-label --no-disk-test --no-net 2>&1 | grep -q "runner-probe-host-e-label.json"; then
    fail "$name" "PROBE_VERBOSE=1 does not print the path"
    return
  fi
  # The GITHUB_OUTPUT file still gets the path, for the action.
  : > "$out/gh_output"
  GITHUB_OUTPUT="$out/gh_output" "$PROBE_SH" "$PROBE" --out "$out" --label host-e-label --no-disk-test --no-net >/dev/null 2>&1
  if ! grep -q "^json=$out/runner-probe-host-e-label.json" "$out/gh_output"; then
    fail "$name" "GITHUB_OUTPUT has no json path"
    return
  fi
  pass "$name"
}

# Case (f): macOS only. The macos section has no host name, user name,
# home path, volume name, UUID or serial number. A system that is not
# macOS gets a skip.
run_case_f() {
  local name="case f (macos section holds no private value)"
  if [ "$(uname -s)" != Darwin ]; then
    skip "$name" "not macOS"
    return
  fi
  local out="$WORK/case-f" f="" g
  mkdir -p "$out"
  if ! FAKE_TOKEN=ghp_x "$PROBE_SH" "$PROBE" --out "$out" --label test-f --no-disk-test --no-net >"$out/probe.log" 2>&1; then
    fail "$name" "probe.sh exited non-zero"
    return
  fi
  for g in "$out"/runner-probe-*.json; do f=$g; done
  if ! verify_output "$name" "$out"; then
    return
  fi
  # The private values of this host. The test may call ioreg; the probe may not.
  local priv="$out/private.txt"
  {
    uname -n
    hostname -s 2>/dev/null
    scutil --get ComputerName 2>/dev/null
    scutil --get LocalHostName 2>/dev/null
    scutil --get HostName 2>/dev/null
    id -un
    printf '%s\n' "$HOME"
    ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null |
      sed -n 's/.*"IOPlatformSerialNumber" = "\(.*\)"/\1/p; s/.*"IOPlatformUUID" = "\(.*\)"/\1/p'
    diskutil info / 2>/dev/null |
      sed -n 's/^[[:space:]]*\(Volume Name\|Volume UUID\|Disk \/ Partition UUID\|Device Node\|Mount Point\):[[:space:]]*//p'
  } | sed '/^[[:space:]]*$/d' | sort -u > "$priv"
  if ! python3 -I -c 'import json,re,sys
d=json.load(open(sys.argv[1]))
m=json.dumps(d["macos"])
bad=[]
if "/Users/" in m or "/private/" in m:
    bad.append("path")
if re.search(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}", m):
    bad.append("uuid")
for line in open(sys.argv[2]):
    v=line.strip()
    # A short value (for example "/" or "Data") says nothing. Skip it.
    if len(v) >= 4 and v in m:
        bad.append("private value")
if bad:
    print("macos section holds: " + ", ".join(sorted(set(bad))))
    sys.exit(1)' "$f" "$priv"; then
    fail "$name" "private value in the macos section"
    return
  fi
  pass "$name"
}

run_case_a
run_case_b
run_case_c
run_case_d
run_case_e
run_case_f

echo "Results: $PASSED passed, $FAILED failed, $SKIPPED skipped"
[ "$FAILED" -eq 0 ]
