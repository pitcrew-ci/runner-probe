#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# probe.sh: record the defaults and the hardware of a CI runner.
#
# Usage: probe.sh [--out DIR] [--label L] [--platform P] [--no-disk-test]
#                 [--disk-mb N] [--no-net] [--egress-geo] [--budget S]
#                 [--verbose]
#
# The script writes runner-probe-SLUG.json and runner-probe-SLUG.md (the
# summary) to DIR. It runs each section in its own process with a time
# limit. A section that fails or times out gets an "error" entry. The
# script always exits 0. By default the final log line has no path, because
# the file name can hold the host name. --verbose (or PROBE_VERBOSE=1) adds
# the path.
#
# Safety rules (README.md, "Safety"):
# - The script never prints an environment value, except GITHUB_* values
#   and an allowlist of runner values. A name with TOKEN, SECRET, KEY,
#   PASSWORD and similar words never gets its value in the output.
# - The script never reads a process command line or environment, the
#   kernel command line, the runner .credentials files or a cloud
#   metadata server. The JIT configuration of a runner is in these places.
# - The script sends no data. The only network requests are the latency
#   checks (HEAD-size requests) and, with --egress-geo only, one request to
#   the Cloudflare trace page.
# - A final pass replaces token patterns and the values of sensitive
#   variables with "[redacted]".
#
# The script needs a POSIX sh and POSIX tools. It runs under dash, busybox
# ash, bash (also 3.2) and the macOS /bin/sh. It needs no bash. It uses
# python3 or jq when one is present (JSON check, fio results). It runs on
# Linux. On macOS and Windows (Git Bash) it collects a smaller set.

# The sections run through "--section NAME" (SC2317). Many lists split
# on white space on purpose (SC2086, SC2046). The probe counts files with
# ls, because the names are not used (SC2012).
# "local" and "ulimit" are not in POSIX. dash, busybox ash, bash and the macOS
# sh all have them, so the blanket disable of SC3043 and SC3045 is on purpose.
# One difference: in dash, "local x" without a value keeps the outer value. So
# a function must set each local variable before it reads it. A test with a
# sentinel value for each bare "local x" found no read before a set.
# shellcheck disable=SC2317,SC2086,SC2046,SC2012,SC1091,SC3043,SC3045
set -u
PROBE_SCHEMA="pitcrew.runner-probe/v1"
PROBE_VERSION=2
SELF="$0"
case $SELF in /*) ;; *) SELF="$(cd "$(dirname "$SELF")" && pwd)/$(basename "$SELF")" ;; esac
# The shell that runs the sections. A section is a child process. It uses
# the shell of the parent: PROBE_SH, else bash when bash runs the script,
# else the first sh in PATH.
if [ -z "${PROBE_SH:-}" ]; then
  if [ -n "${BASH:-}" ]; then PROBE_SH=$BASH; else PROBE_SH=$(command -v sh 2>/dev/null || echo /bin/sh); fi
fi

# ---------- Helpers ----------

PROBE_TAB=$(printf '\t')
PROBE_CR=$(printf '\r')

have() { command -v "$1" >/dev/null 2>&1; }

case "$(uname -s 2>/dev/null)" in
  Linux) OS_KIND=linux ;;
  Darwin) OS_KIND=macos ;;
  MINGW*|MSYS*|CYGWIN*) OS_KIND=windows ;;
  *) OS_KIND=other ;;
esac

# The time limit tool: GNU timeout, gtimeout (Homebrew), perl alarm, none.
if have timeout; then TO_KIND=timeout
elif have gtimeout; then TO_KIND=gtimeout
elif have perl; then TO_KIND=perl
else TO_KIND=none; fi

# to SECONDS COMMAND...: run an external command with a time limit.
to() {
  local s=$1; shift
  case $TO_KIND in
    timeout) timeout -k 2 "$s" "$@" ;;
    gtimeout) gtimeout -k 2 "$s" "$@" ;;
    perl) perl -e '$t = shift @ARGV; alarm $t; exec @ARGV or exit 127' "$s" "$@" ;;
    *) "$@" ;;
  esac
}

# now_ms: the Unix time in milliseconds.
now_ms() {
  local t="" bt up
  # BSD date has no %N. On macOS go straight to perl.
  [ "$OS_KIND" = macos ] || t=$(date +%s%3N 2>/dev/null)
  case $t in
    *[!0-9]*|'') ;;
    *) if [ ${#t} -ge 13 ]; then echo "$t"; return; fi ;;
  esac
  if have perl; then perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; return; fi
  # Linux with no GNU date and no perl (Alpine): the boot time of /proc/stat
  # plus /proc/uptime. The resolution is 10 ms. It is the same value source
  # in all processes of the probe.
  if [ "$OS_KIND" = linux ] && [ -r /proc/uptime ]; then
    bt=$(sed -n 's/^btime //p' /proc/stat 2>/dev/null)
    up=$(cut -d' ' -f1 /proc/uptime 2>/dev/null | tr -d .)
    case $bt$up in
      ''|*[!0-9]*) ;;
      *)
        # Remove the leading zeros: 08 is not a valid number in $(( )).
        while :; do case $up in 0?*) up=${up#0} ;; *) break ;; esac; done
        echo $((bt * 1000 + up * 10)); return ;;
    esac
  fi
  echo $(($(date +%s) * 1000))
}

# clock_res: the resolution of now_ms in ms (1, 10 or 1000).
clock_res() {
  local t=""
  [ "$OS_KIND" = macos ] || t=$(date +%s%3N 2>/dev/null)
  case $t in
    *[!0-9]*|'') ;;
    *) if [ ${#t} -ge 13 ]; then echo 1; return; fi ;;
  esac
  if have perl; then echo 1; return; fi
  if [ "$OS_KIND" = linux ] && [ -r /proc/uptime ] && [ -r /proc/stat ]; then echo 10; return; fi
  echo 1000
}

# rd FILE: the first line of a file, or nothing.
rd() { [ -r "$1" ] && head -n 1 "$1" 2>/dev/null; }

# line1 COMMAND...: the first non-empty output line of a command (5 s limit).
line1() { to 8 "$@" 2>&1 </dev/null | sed -n '/[^[:space:]]/{p;q;}' | cut -c1-160; }

# kv FILE KEY: the value of "KEY: value" or "KEY = value" in a file.
kv() { sed -n "s/^$2[[:space:]]*[:=][[:space:]]*//p" "$1" 2>/dev/null | head -n 1; }

# q STRING [MAX]: a JSON string. It keeps printable ASCII only.
q() {
  local s e max=${2:-512}
  case $1 in
    # Safe characters only: no filter, no process.
    *[!A-Za-z0-9._/:=,@%+' '-]*) s=$(printf '%s' "$1" | LC_ALL=C tr -cd '\11\12\15\40-\176') ;;
    *) s=$1 ;;
  esac
  case $s in
    *[!A-Za-z0-9._/:=,@%+' '-]*)
      # Slow path: escape the backslash, the quote, tab, CR and newline.
      # The "." at the end keeps a trailing newline through the sed pipe.
      e=$(printf "%.${max}s." "$s" | sed -e ':a' -e '$!{N;ba' -e '}' \
        -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/$PROBE_TAB/\\\\t/g" -e "s/$PROBE_CR/\\\\r/g" -e 's/\n/\\n/g')
      printf '"%s"' "${e%.}"
      ;;
    *) printf "\"%.${max}s\"" "$s" ;;
  esac
}

# The object builder. O holds the fields of the current object.
O=""
add() { O="${O:+$O,}\"$1\":$2"; }
# fs KEY VALUE [MAX]: a string field; an empty value gives null.
fs() { if [ -n "${2:-}" ]; then add "$1" "$(q "$2" "${3:-512}")"; else add "$1" null; fi; }
# fn KEY VALUE: a number field; a value that is not a number gives null.
fn() {
  local v=${2:-}
  if is_num "$v"; then
    while :; do
      case $v in 0[0-9]*) v=${v#0} ;; *) break ;; esac
    done
    add "$1" "$v"
  else
    add "$1" null
  fi
}
# is_num TEXT: exit 0 for an integer or a decimal number (optional minus sign).
is_num() {
  local w=${1#-} i f
  case $w in ''|.*|*.|*[!0-9.]*) return 1 ;; esac
  i=${w%%.*}
  case $w in *.*) f=${w#*.} ;; *) f=0 ;; esac
  case $i$f in *[!0-9]*) return 1 ;; esac
  return 0
}
# fb KEY 0|1: a boolean field.
fb() { if [ "${2:-0}" = 1 ]; then add "$1" true; else add "$1" false; fi; }
# fr KEY RAWJSON: a field with a JSON value.
fr() { add "$1" "$2"; }
obj() { printf '{%s}' "$O"; }

# ja ITEM...: a JSON array of strings.
ja() {
  local out="" i
  for i in "$@"; do out="${out:+$out,}$(q "$i" 200)"; done
  printf '[%s]' "$out"
}

# sum LABEL VALUE: a line for the job summary.
sum() { [ -n "${PROBE_WORK:-}" ] && printf '%s\t%s\n' "$1" "$2" >> "$PROBE_WORK/sum.$SECTION"; }

# ms_of SECONDS_WITH_DECIMALS: milliseconds (integer).
ms_of() { awk -v x="$1" 'BEGIN { printf "%d", x * 1000 + 0.5 }'; }

# mib KB: KiB to MiB (integer).
mib() { case ${1:-} in ''|*[!0-9]*) echo "" ;; *) echo $(($1 / 1024)) ;; esac; }

# sensitive NAME: exit 0 when the name of a variable can hold a secret.
sensitive() {
  # The patterns hold both cases, so no process starts (a fork is slow on Windows).
  case $1 in
    [Pp][Ww][Dd]|[Oo][Ll][Dd][Pp][Ww][Dd]) return 1 ;;
  esac
  case $1 in
    *[Tt][Oo][Kk][Ee][Nn]*|*[Ss][Ee][Cc][Rr][Ee][Tt]*|*[Kk][Ee][Yy]*|*[Pp][Aa][Ss][Ss]*|*[Pp][Ww][Dd]*|*[Cc][Rr][Ee][Dd]*|*[Jj][Ii][Tt]*|*[Aa][Uu][Tt][Hh]*|*[Cc][Oo][Oo][Kk][Ii][Ee]*|*[Pp][Rr][Ii][Vv][Aa][Tt][Ee]*|*[Ss][Ee][Ss][Ss][Ii][Oo][Nn]*|*[Ss][Ii][Gg][Nn][Aa][Tt][Uu][Rr][Ee]*|*[Cc][Ee][Rr][Tt]*|*[Ss][Aa][Ss]*|*[Cc][Oo][Nn][Nn]*[Ss][Tt][Rr]*) return 0 ;;
  esac
  return 1
}

# The Runner.Worker and Runner.Listener processes (the process name only).
worker_pid() { have pgrep && pgrep -o -x Runner.Worker 2>/dev/null | head -n 1; }
listener_pid() { have pgrep && pgrep -o -x Runner.Listener 2>/dev/null | head -n 1; }

# start_ms PID: the start time of a process in Unix ms (Linux /proc only).
start_ms() {
  local pid=$1 st rest hz bt
  [ -r "/proc/$pid/stat" ] || return 0
  st=$(cat "/proc/$pid/stat" 2>/dev/null) || return 0
  rest=${st##*) }
  # Field 22 of stat is field 20 after "pid (comm) ".
  set -- $rest
  [ $# -ge 20 ] || return 0
  hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
  bt=$(sed -n 's/^btime //p' /proc/stat)
  [ -n "$bt" ] || return 0
  echo $((bt * 1000 + ${20} * 1000 / hz))
}

# runner_root: the directory of the runner (the parent of bin/).
runner_root() {
  local pid exe
  pid=$(worker_pid)
  [ -n "$pid" ] || pid=$(listener_pid)
  [ -n "$pid" ] || return 0
  if [ -e "/proc/$pid/exe" ]; then
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
  else
    exe=$(ps -o comm= -p "$pid" 2>/dev/null)
  fi
  case $exe in */bin/Runner.*) dirname "$(dirname "$exe")" ;; esac
}

# ---------- Sections ----------
# Each section prints one JSON object. It must not print anything else.

s_meta() {
  fs schema "$PROBE_SCHEMA"
  fn probe_version "$PROBE_VERSION"
  fs label "${PROBE_LABEL:-}"
  fs platform "${PROBE_PLATFORM:-}"
  fs start_utc "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  fn start_ms "${PROBE_T0_MS:-}"
  fs runner_os "${RUNNER_OS:-}"
  fs runner_arch "${RUNNER_ARCH:-}"
  fs runner_environment "${RUNNER_ENVIRONMENT:-}"
  fs runner_name "${RUNNER_NAME:-}"
  fs image_os "${ImageOS:-}"
  fs image_version "${ImageVersion:-}"
  fs repository "${GITHUB_REPOSITORY:-}"
  fn run_id "${GITHUB_RUN_ID:-}"
  fn run_attempt "${GITHUB_RUN_ATTEMPT:-}"
  fs job "${GITHUB_JOB:-}"
  fn check_run_id "${PROBE_CHECK_RUN_ID:-}"
  fs os_kind "$OS_KIND"
  fs bash_version "${BASH_VERSION:-}"
  fs timeout_tool "$TO_KIND"
  fb python3 "$(have python3 && echo 1)"
  fb jq "$(have jq && echo 1)"
  fb curl "$(have curl && echo 1)"
  fb disk_test "${PROBE_DISK_TEST:-0}"
  fn disk_test_mb "${PROBE_DISK_MB:-}"
  fn clock_resolution_ms "${PROBE_CLOCK_RES:-}"
  fb net_checks "${PROBE_NET:-0}"
  fb egress_geo "${PROBE_EGRESS_GEO:-0}"
  obj
}

s_os() {
  local up bt
  fs kernel_name "$(uname -s 2>/dev/null)"
  fs kernel_release "$(uname -r 2>/dev/null)"
  fs kernel_version "$(uname -v 2>/dev/null)"
  fs machine "$(uname -m 2>/dev/null)"
  fs hostname "$(uname -n 2>/dev/null)"
  fs timezone "$(date +%Z%z 2>/dev/null)"
  case $OS_KIND in
    linux)
      fs id "$(. /etc/os-release 2>/dev/null; printf '%s\n' "${ID:-}")"
      fs version_id "$(. /etc/os-release 2>/dev/null; printf '%s\n' "${VERSION_ID:-}")"
      fs pretty_name "$(. /etc/os-release 2>/dev/null; printf '%s\n' "${PRETTY_NAME:-}")"
      up=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
      fn uptime_s "${up%%.*}"
      bt=$(sed -n 's/^btime //p' /proc/stat 2>/dev/null)
      fn boot_unix "$bt"
      fs pid1 "$(rd /proc/1/comm)"
      fs loadavg "$(rd /proc/loadavg)"
      fn page_size "$(getconf PAGESIZE 2>/dev/null)"
      sum "OS" "$(. /etc/os-release 2>/dev/null; printf '%s\n' "${PRETTY_NAME:-?}"), kernel $(uname -r) $(uname -m)"
      sum "Uptime at probe start" "${up%%.*} s"
      ;;
    macos)
      fs id macos
      fs version_id "$(line1 sw_vers -productVersion)"
      fs build "$(line1 sw_vers -buildVersion)"
      bt=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*sec = \([0-9]*\).*/\1/p')
      fn boot_unix "$bt"
      [ -n "$bt" ] && fn uptime_s "$(($(date +%s) - bt))"
      sum "OS" "macOS $(line1 sw_vers -productVersion), $(uname -m)"
      ;;
    windows)
      fs id windows
      fs pretty_name "$(to 20 powershell -NoProfile -Command '(Get-CimInstance Win32_OperatingSystem).Caption' 2>/dev/null | tr -d '\r' | head -n 1)"
      fs version_id "$(to 20 powershell -NoProfile -Command '[Environment]::OSVersion.Version.ToString()' 2>/dev/null | tr -d '\r' | head -n 1)"
      up=$(to 20 powershell -NoProfile -Command '[int]((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalSeconds' 2>/dev/null | tr -d '\r' | head -n 1)
      fn uptime_s "$up"
      sum "OS" "Windows ($(uname -s))"
      ;;
  esac
  obj
}

# isa_level FLAGS: the x86-64 micro-architecture level (v1 to v4).
isa_level() {
  local f=" $1 " lvl=v1 x ok
  ok=1; for x in cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3; do case $f in *" $x "*) ;; *) ok=0 ;; esac; done
  [ $ok = 1 ] || { echo $lvl; return; }; lvl=v2
  ok=1; for x in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; do case $f in *" $x "*) ;; *) ok=0 ;; esac; done
  [ $ok = 1 ] || { echo $lvl; return; }; lvl=v3
  ok=1; for x in avx512f avx512bw avx512cd avx512dq avx512vl; do case $f in *" $x "*) ;; *) ok=0 ;; esac; done
  [ $ok = 1 ] && lvl=v4
  echo $lvl
}

s_cpu() {
  local model flags n lsc a b steal
  case $OS_KIND in
    linux)
      model=$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -n 1)
      lsc=""
      if have lscpu; then lsc=$(LC_ALL=C to 8 lscpu 2>/dev/null); fi
      if [ -z "$model" ] && [ -n "$lsc" ]; then model=$(printf '%s\n' "$lsc" | sed -n 's/^Model name:[[:space:]]*//p' | head -n 1); fi
      fs model "$model"
      fs vendor "$(sed -n 's/^vendor_id[[:space:]]*: //p' /proc/cpuinfo | head -n 1)"
      fn nproc "$(nproc 2>/dev/null)"
      fn online "$(getconf _NPROCESSORS_ONLN 2>/dev/null)"
      fn processors "$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
      fs online_list "$(rd /sys/devices/system/cpu/online)"
      fs mhz "$(sed -n 's/^cpu MHz[[:space:]]*: //p' /proc/cpuinfo | head -n 1)"
      if [ -n "$lsc" ]; then
        local k key
        for k in "Architecture" "Socket(s)" "Core(s) per socket" "Thread(s) per core" "NUMA node(s)" \
          "CPU max MHz" "L1d cache" "L2 cache" "L3 cache" "Hypervisor vendor" "Virtualization type" "Virtualization"; do
          key=$(printf '%s' "$k" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '_' | sed 's/__*/_/g; s/_$//')
          fs "lscpu_$key" "$(printf '%s\n' "$lsc" | sed -n "s/^$k:[[:space:]]*//p" | head -n 1)"
        done
      fi
      flags=$(sed -n 's/^flags[[:space:]]*: //p' /proc/cpuinfo | head -n 1)
      [ -n "$flags" ] || flags=$(sed -n 's/^Features[[:space:]]*: //p' /proc/cpuinfo | head -n 1)
      fs flags "$flags" 8192
      case "$(uname -m)" in
        x86_64) fs isa_level "x86-64-$(isa_level "$flags")" ;;
        *) fs isa_level "" ;;
      esac
      for n in avx2 avx512f amx_tile sha_ni aes vmx svm hypervisor sve sve2; do
        case " $flags " in *" $n "*) fb "has_$n" 1 ;; *) fb "has_$n" 0 ;; esac
      done
      # CPU steal: one 1 s sample of /proc/stat.
      a=$(sed -n 's/^cpu  //p' /proc/stat)
      sleep 1
      b=$(sed -n 's/^cpu  //p' /proc/stat)
      steal=$(printf '%s\n%s\n' "$a" "$b" | awk 'NR==1{for(i=1;i<=NF;i++)x[i]=$i; next}
        {t=0; for(i=1;i<=NF;i++){d[i]=$i-x[i]; if(i<=8)t+=d[i]} if(t>0) printf "%.2f %.2f", 100*d[8]/t, 100*(d[1]+d[2]+d[3])/t}')
      fs steal_pct_1s "${steal%% *}"
      fs busy_pct_1s "${steal##* }"
      sum "CPU" "${model:-?}; nproc $(nproc 2>/dev/null), online $(getconf _NPROCESSORS_ONLN 2>/dev/null)"
      case "$(uname -m)" in x86_64) sum "ISA level" "x86-64-$(isa_level "$flags")" ;; esac
      sum "CPU steal (1 s)" "${steal%% *} %"
      ;;
    macos)
      model=$(sc machdep.cpu.brand_string)
      fs model "$model"
      fn nproc "$(sc hw.ncpu)"
      fn physical "$(sc hw.physicalcpu)"
      fn logical "$(sc hw.logicalcpu)"
      fn perf_cores "$(sc hw.perflevel0.physicalcpu)"
      fn eff_cores "$(sc hw.perflevel1.physicalcpu)"
      fs flags "$(sc machdep.cpu.features)" 4096
      sum "CPU" "${model:-?}; $(sc hw.ncpu) CPUs"
      ;;
    windows)
      fs model "${PROCESSOR_IDENTIFIER:-}"
      fn nproc "${NUMBER_OF_PROCESSORS:-}"
      fs name "$(to 20 powershell -NoProfile -Command '(Get-CimInstance Win32_Processor | Select-Object -First 1).Name' 2>/dev/null | tr -d '\r' | head -n 1)"
      sum "CPU" "${PROCESSOR_IDENTIFIER:-?}; ${NUMBER_OF_PROCESSORS:-?} CPUs"
      ;;
  esac
  obj
}

s_memory() {
  local mt ma st sf swaps="" line save
  case $OS_KIND in
    linux)
      mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
      ma=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
      st=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)
      sf=$(awk '/^SwapFree:/{print $2}' /proc/meminfo)
      fn total_mb "$(mib "$mt")"
      fn available_mb "$(mib "$ma")"
      fn swap_total_mb "$(mib "$st")"
      fn swap_free_mb "$(mib "$sf")"
      fn hugepages_total "$(awk '/^HugePages_Total:/{print $2}' /proc/meminfo)"
      while read -r name type size used prio; do
        [ "$name" = Filename ] && continue
        [ -n "$name" ] || continue
        save=$O; O=""
        fs name "$name"; fs type "$type"; fn size_mb "$(mib "$size")"; fn prio "$prio"
        swaps="${swaps:+$swaps,}$(obj)"; O=$save
      done < /proc/swaps
      fr swaps "[$swaps]"
      fs zswap "$(rd /sys/module/zswap/parameters/enabled)"
      fn zram_devices "$(ls -d /sys/block/zram* 2>/dev/null | wc -l | tr -d ' ')"
      fs thp "$(rd /sys/kernel/mm/transparent_hugepage/enabled | sed -n 's/.*\[\(.*\)\].*/\1/p')"
      fs thp_defrag "$(rd /sys/kernel/mm/transparent_hugepage/defrag | sed -n 's/.*\[\(.*\)\].*/\1/p')"
      fn dirty_ratio "$(rd /proc/sys/vm/dirty_ratio)"
      fn dirty_background_ratio "$(rd /proc/sys/vm/dirty_background_ratio)"
      fn dirty_expire_centisecs "$(rd /proc/sys/vm/dirty_expire_centisecs)"
      fn dirty_writeback_centisecs "$(rd /proc/sys/vm/dirty_writeback_centisecs)"
      fn swappiness "$(rd /proc/sys/vm/swappiness)"
      fn overcommit_memory "$(rd /proc/sys/vm/overcommit_memory)"
      sum "Memory" "$(mib "$mt") MiB total, $(mib "$ma") MiB available"
      sum "Swap" "$(mib "$st") MiB"
      ;;
    macos)
      mt=$(sc hw.memsize)
      case $mt in *[!0-9]*) mt="" ;; esac
      [ -n "$mt" ] && fn total_mb $((mt / 1048576))
      fs swapusage "$(sc vm.swapusage)"
      fs thp ""; fs thp_defrag ""; fn dirty_ratio ""; fn dirty_background_ratio ""
      fn dirty_expire_centisecs ""; fn dirty_writeback_centisecs ""
      [ -n "$mt" ] && sum "Memory" "$((mt / 1048576)) MiB total"
      ;;
    windows)
      mt=$(to 20 powershell -NoProfile -Command '(Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize' 2>/dev/null | tr -d '\r' | head -n 1)
      fn total_mb "$(mib "$mt")"
      fs thp ""; fs thp_defrag ""; fn dirty_ratio ""; fn dirty_background_ratio ""
      fn dirty_expire_centisecs ""; fn dirty_writeback_centisecs ""
      sum "Memory" "$(mib "$mt") MiB total"
      ;;
  esac
  obj
}

# psi_avg10 FILE: the avg10 value on the "some" line of a /proc/pressure file.
psi_avg10() {
  [ -r "$1" ] || return 0
  awk '$1=="some"{for(i=2;i<=NF;i++) if($i ~ /^avg10=/){sub(/^avg10=/,"",$i); print $i; exit}}' "$1" 2>/dev/null
}

s_cgroup() {
  if [ "$OS_KIND" != linux ]; then
    fn psi_cpu_some_avg10 ""; fn psi_io_some_avg10 ""; fn psi_memory_some_avg10 ""
    obj; return
  fi
  local path d v quota period mem cgv
  if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
    cgv=v2; fs version v2
    path=$(sed -n 's/^0:://p' /proc/self/cgroup | head -n 1)
    fs path "$path"
    d="/sys/fs/cgroup$path"
    fs cpu_max "$(rd "$d/cpu.max")"
    fs memory_max "$(rd "$d/memory.max")"
    fs memory_high "$(rd "$d/memory.high")"
    fs memory_swap_max "$(rd "$d/memory.swap.max")"
    fs pids_max "$(rd "$d/pids.max")"
    fs cpuset_effective "$(rd "$d/cpuset.cpus.effective")"
    # The tightest limit on the path up to the root.
    local cpus="" memlim="" cur=$path
    while :; do
      d="/sys/fs/cgroup$cur"
      v=$(rd "$d/cpu.max")
      set -- $v
      if [ $# = 2 ] && [ "$1" != max ]; then
        v=$(awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", a / b }')
        if [ -z "$cpus" ] || awk -v a="$v" -v b="$cpus" 'BEGIN { exit !(a < b) }'; then cpus=$v; fi
      fi
      v=$(rd "$d/memory.max")
      case $v in ''|max) ;; *) if [ -z "$memlim" ] || [ "$v" -lt "$memlim" ]; then memlim=$v; fi ;; esac
      [ -z "$cur" ] || [ "$cur" = / ] && break
      cur=$(dirname "$cur")
    done
    fs effective_cpus "$cpus"
    if [ -n "$memlim" ]; then fn effective_memory_mb $((memlim / 1048576)); else fn effective_memory_mb ""; fi
  else
    cgv=v1; fs version v1
    path=$(sed -n 's/^[0-9]*:[^:]*cpu,cpuacct[^:]*://p; s/^[0-9]*:cpu://p' /proc/self/cgroup | head -n 1)
    fs path "$path"
    quota=$(rd "/sys/fs/cgroup/cpu,cpuacct$path/cpu.cfs_quota_us"); [ -n "$quota" ] || quota=$(rd /sys/fs/cgroup/cpu/cpu.cfs_quota_us)
    period=$(rd "/sys/fs/cgroup/cpu,cpuacct$path/cpu.cfs_period_us"); [ -n "$period" ] || period=$(rd /sys/fs/cgroup/cpu/cpu.cfs_period_us)
    fn cfs_quota_us "$quota"
    fn cfs_period_us "$period"
    cpus=""
    case $quota in ''|-1) ;; *) cpus=$(awk -v a="$quota" -v b="$period" 'BEGIN { if (b > 0) printf "%.2f", a / b }') ;; esac
    fs effective_cpus "$cpus"
    mem=$(rd /sys/fs/cgroup/memory/memory.limit_in_bytes)
    # A value of 2^60 or more means no limit.
    if [ -n "$mem" ] && [ ${#mem} -lt 18 ]; then fn effective_memory_mb $((mem / 1048576)); else fn effective_memory_mb ""; fi
    memlim=$mem
  fi
  fn psi_cpu_some_avg10 "$(psi_avg10 /proc/pressure/cpu)"
  fn psi_io_some_avg10 "$(psi_avg10 /proc/pressure/io)"
  fn psi_memory_some_avg10 "$(psi_avg10 /proc/pressure/memory)"
  sum "cgroup" "$cgv, CPU limit ${cpus:-none}, memory limit $( [ -n "${memlim:-}" ] && [ ${#memlim} -lt 18 ] && echo "$((memlim / 1048576)) MiB" || echo none)"
  obj
}

s_disk() {
  local p seen=" " items="" line dev type size used avail pct mnt save b n root_opts="" sm am
  for p in / "${GITHUB_WORKSPACE:-}" "${RUNNER_TEMP:-}" "${RUNNER_TOOL_CACHE:-}" "${HOME:-}" /tmp /var/lib/docker /mnt; do
    if [ -z "$p" ] || [ ! -d "$p" ]; then continue; fi
    if [ "$OS_KIND" = linux ]; then
      line=$(to 10 df -PkT "$p" 2>/dev/null | tail -n 1)
      set -- $line
      [ $# -ge 7 ] || continue
      dev=$1 type=$2 size=$3 used=$4 avail=$5 pct=$6 mnt=$7
    else
      line=$(to 10 df -Pk "$p" 2>/dev/null | tail -n 1)
      set -- $line
      [ $# -ge 6 ] || continue
      dev=$1 size=$2 used=$3 avail=$4 pct=$5 mnt=$6
      type=$(mount 2>/dev/null | sed -n "s|^.* on $mnt (\([^,)]*\).*|\1|p" | head -n 1)
    fi
    case $seen in *" $mnt "*) continue ;; esac
    seen="$seen$mnt "
    save=$O; O=""
    fs path "$p"; fs mount "$mnt"; fs device "$dev"; fs fstype "$type"
    fn size_mb "$(mib "$size")"; fn used_mb "$(mib "$used")"; fn avail_mb "$(mib "$avail")"; fs used_pct "$pct"
    items="${items:+$items,}$(obj)"; O=$save
    sm=$(mib "$size"); am=$(mib "$avail")
    sum "Disk $mnt" "$type, $((${sm:-0} / 1024)) GiB, $((${am:-0} / 1024)) GiB free ($p)"
  done
  fr filesystems "[$items]"
  if [ "$OS_KIND" = linux ]; then
    items=""
    for b in /sys/block/*; do
      n=$(basename "$b")
      case $n in loop*|ram*) continue ;; esac
      save=$O; O=""
      fs name "$n"
      size=$(rd "$b/size")
      if [ -n "$size" ]; then fn size_mb $((size / 2048)); else fn size_mb ""; fi
      fn rotational "$(rd "$b/queue/rotational")"
      fs model "$(rd "$b/device/model" | sed 's/[[:space:]]*$//')"
      fs vendor "$(rd "$b/device/vendor" | sed 's/[[:space:]]*$//')"
      fs scheduler "$(rd "$b/queue/scheduler" | sed -n 's/.*\[\(.*\)\].*/\1/p')"
      fn logical_block "$(rd "$b/queue/logical_block_size")"
      fs driver "$(basename "$(readlink "$b/device/driver" 2>/dev/null || readlink "$b/device/device/driver" 2>/dev/null)" 2>/dev/null)"
      items="${items:+$items,}$(obj)"; O=$save
    done
    fr block_devices "[$items]"
    sum "Block devices" "$(for b in /sys/block/*; do n=$(basename "$b"); case $n in loop*|ram*) continue ;; esac; s=$(rd "$b/size"); printf '%s %sG %s; ' "$n" "$(( ${s:-0} / 2097152 ))" "$(rd "$b/device/model" | sed 's/[[:space:]]*$//')"; done)"
    if [ -r /proc/mounts ]; then
      root_opts=$(awk '$2=="/"{opts=$4} END{if(opts!="") print opts}' /proc/mounts 2>/dev/null)
    fi
  elif [ "$OS_KIND" = macos ]; then
    root_opts=$(mount 2>/dev/null | sed -n 's|^.* on / (\(.*\))$|\1|p' | head -n 1)
  fi
  # Drop every option whose value holds a path (lowerdir, upperdir, workdir).
  # A path can name the host user or the host storage.
  root_opts=$(printf '%s' "$root_opts" | awk -F, '{r=""; for(i=1;i<=NF;i++){if($i ~ /\//) continue; r=r (r==""?"":",") $i} print substr(r,1,300)}')
  fs root_mount_options "$root_opts"
  obj
}

# fio_json FILE: "read_iops write_iops read_kbps write_kbps" from fio JSON.
fio_json() {
  if have python3; then
    python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1]))["jobs"][0]
print(int(d["read"]["iops"]), int(d["write"]["iops"]), int(d["read"]["bw"]), int(d["write"]["bw"]))' "$1" 2>/dev/null
  elif have jq; then
    jq -r '.jobs[0] | "\(.read.iops|floor) \(.write.iops|floor) \(.read.bw) \(.write.bw)"' "$1" 2>/dev/null
  fi
}

s_disk_test() {
  [ "${PROBE_DISK_TEST:-0}" = 1 ] || { fs skipped "disabled"; obj; return; }
  local dir=${PROBE_DISK_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}} mb=${PROBE_DISK_MB:-256} t0 t1 ms mode r
  local gnu=0
  dd --version >/dev/null 2>&1 && gnu=1
  # f is global: the EXIT trap runs after the function returns (dash).
  f="$dir/runner-probe-dd.$$"
  trap 'rm -f "$f" "$f.fio"* 2>/dev/null' EXIT
  fs dir "$dir"
  fs fstype "$( [ "$OS_KIND" = linux ] && df -PT "$dir" 2>/dev/null | awk 'NR==2{print $2}')"
  fn size_mb "$mb"
  fs data "zeros (a compressing file system shows high numbers)"
  # Write: O_DIRECT when the file system takes it, else buffered + sync.
  mode=""
  if [ $gnu = 1 ]; then
    t0=$(now_ms)
    if to 60 dd if=/dev/zero of="$f" bs=1048576 count="$mb" oflag=direct 2>/dev/null; then
      t1=$(now_ms); mode=direct
    fi
  fi
  if [ -z "$mode" ]; then
    rm -f "$f"
    t0=$(now_ms)
    if to 60 dd if=/dev/zero of="$f" bs=1048576 count="$mb" 2>/dev/null && to 30 sync; then
      t1=$(now_ms); mode="buffered+sync"
    fi
  fi
  if [ -n "$mode" ]; then
    ms=$((t1 - t0)); [ $ms -gt 0 ] || ms=1
    fs write_mode "$mode"; fn write_ms "$ms"
    # With a 1 s clock a rate is false. Give null.
    r=n/a
    if [ "${PROBE_CLOCK_RES:-1}" -lt 1000 ]; then
      r=$((mb * 1000 / ms))
      fn write_mibps "$r"
    else
      fn write_mibps ""
    fi
    mode=""
    if [ $gnu = 1 ]; then
      t0=$(now_ms)
      if to 60 dd if="$f" of=/dev/null bs=1048576 iflag=direct 2>/dev/null; then t1=$(now_ms); mode=direct; fi
    fi
    if [ -z "$mode" ]; then
      t0=$(now_ms)
      if to 60 dd if="$f" of=/dev/null bs=1048576 2>/dev/null; then t1=$(now_ms); mode="buffered (page cache likely)"; fi
    fi
    if [ -n "$mode" ]; then
      ms=$((t1 - t0)); [ $ms -gt 0 ] || ms=1
      fs read_mode "$mode"; fn read_ms "$ms"
      if [ "${PROBE_CLOCK_RES:-1}" -lt 1000 ]; then
        fn read_mibps $((mb * 1000 / ms))
        sum "Disk test ($dir)" "write $r MiB/s, read $((mb * 1000 / ms)) MiB/s ($mode), $mb MiB"
      else
        fn read_mibps ""
        sum "Disk test ($dir)" "rates n/a (the clock has 1 s resolution), $mb MiB, $mode"
      fi
    fi
  else
    fs error "dd write failed"
  fi
  rm -f "$f"
  # fio: 4k random read and write, queue depth 32, 5 s each.
  if have fio && { have python3 || have jq; }; then
    local eng=psync rw out
    [ "$OS_KIND" = linux ] && eng=libaio
    [ "$OS_KIND" = macos ] && eng=posixaio
    fs fio_version "$(line1 fio --version)"
    for rw in randread randwrite; do
      out="$f.fio.$rw.json"
      to 40 fio --name=probe --filename="$f.fio" --size="${mb}M" --rw=$rw --bs=4k --iodepth=32 \
        --ioengine=$eng --direct=1 --runtime=5 --time_based --ramp_time=1 \
        --output-format=json --output="$out" >/dev/null 2>&1
      set -- $(fio_json "$out")
      if [ $# = 4 ]; then
        case $rw in randread) fn fio_randread_4k_iops "$1"; r=$1 ;; randwrite) fn fio_randwrite_4k_iops "$2"; sum "fio 4k qd32" "read $r IOPS, write $2 IOPS" ;; esac
      fi
    done
    rm -f "$f.fio"*
  else
    fs fio_version ""
  fi
  obj
}

s_tmpfs() {
  [ "$OS_KIND" = linux ] || { obj; return; }
  local items="" dev mnt type _opts _rest n=0 size save tmp_type
  while read -r dev mnt type _opts _rest; do
    [ "$type" = tmpfs ] || continue
    n=$((n + 1)); [ $n -le 20 ] || break
    size=$(df -Pk "$mnt" 2>/dev/null | awk 'NR==2{print $2}')
    save=$O; O=""
    fs mount "$mnt"; fn size_mb "$(mib "$size")"
    items="${items:+$items,}$(obj)"; O=$save
  done < /proc/mounts
  fr mounts "[$items]"
  tmp_type=$(df -PT /tmp 2>/dev/null | awk 'NR==2{print $2}')
  fs tmp_fstype "$tmp_type"
  fn dev_shm_mb "$(mib "$(df -Pk /dev/shm 2>/dev/null | awk 'NR==2{print $2}')")"
  sum "tmpfs" "/tmp is ${tmp_type:-?}; /dev/shm $(mib "$(df -Pk /dev/shm 2>/dev/null | awk 'NR==2{print $2}')") MiB"
  obj
}

s_network() {
  local items="" i n save defif mtus="" ns="" search="" ndots="" v6=0 v6route=0 tr loc colo
  if [ "$OS_KIND" = linux ]; then
    defif=$(awk '$2=="00000000"{print $1; exit}' /proc/net/route 2>/dev/null)
    fs default_iface "$defif"
    for i in /sys/class/net/*; do
      n=$(basename "$i")
      # Skip the loopback and the virtual links of containers.
      case $n in lo|veth*|docker*|br-*|virbr*|cni*|flannel*|cali*) continue ;; esac
      save=$O; O=""
      fs name "$n"; fn mtu "$(rd "$i/mtu")"; fs state "$(rd "$i/operstate")"
      fn speed_mbps "$(rd "$i/speed" 2>/dev/null)"
      fs driver "$(basename "$(readlink "$i/device/driver" 2>/dev/null)" 2>/dev/null)"
      items="${items:+$items,}$(obj)"; O=$save
      [ "$n" = "$defif" ] && mtus=$(rd "$i/mtu")
    done
    fr interfaces "[$items]"
    awk '$4=="00" && $6!="lo"{f=1} END{exit !f}' /proc/net/if_inet6 2>/dev/null && v6=1
    awk '$1=="00000000000000000000000000000000" && $2=="00" && $10!="lo"{f=1} END{exit !f}' /proc/net/ipv6_route 2>/dev/null && v6route=1
  elif [ "$OS_KIND" = macos ]; then
    defif=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
    fs default_iface "$defif"
    [ -n "$defif" ] && mtus=$(ifconfig "$defif" 2>/dev/null | sed -n 's/.*mtu \([0-9]*\).*/\1/p' | head -n 1)
  fi
  fn default_mtu "$mtus"
  fb ipv6_global_address "$v6"
  fb ipv6_default_route "$v6route"
  if [ -r /etc/resolv.conf ]; then
    ns=$(awk '$1=="nameserver"{print $2}' /etc/resolv.conf | head -n 8)
    search=$(awk '$1=="search"||$1=="domain"{$1=""; print}' /etc/resolv.conf | head -n 1)
    fr resolv_nameservers "$(ja $ns)"
    fs resolv_search "$search"
    fs resolv_options "$(awk '$1=="options"{$1=""; print}' /etc/resolv.conf | head -n 1)"
    ndots=$(awk '$1=="options"{for(i=2;i<=NF;i++) if($i ~ /^ndots:[0-9]+$/){sub(/^ndots:/,"",$i); v=$i}} END{if(v!="") print v}' /etc/resolv.conf 2>/dev/null)
  fi
  fn resolv_ndots "$ndots"
  if have resolvectl; then
    fs resolved_dns "$(to 5 resolvectl dns 2>/dev/null | tr '\n' ';' | cut -c1-300)"
  fi
  # Proxy settings: presence only. A proxy URL can hold a password.
  fb http_proxy_set "$( [ -n "${HTTP_PROXY:-}${http_proxy:-}" ] && echo 1)"
  fb https_proxy_set "$( [ -n "${HTTPS_PROXY:-}${https_proxy:-}" ] && echo 1)"
  fb no_proxy_set "$( [ -n "${NO_PROXY:-}${no_proxy:-}" ] && echo 1)"
  if [ "${PROBE_EGRESS_GEO:-0}" = 1 ] && have curl; then
    # The Cloudflare trace page: only the country (loc) and the
    # Cloudflare location (colo) go to the output, not the IP address.
    tr=$(to 10 curl -sS --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    loc=$(printf '%s\n' "$tr" | sed -n 's/^loc=//p'); colo=$(printf '%s\n' "$tr" | sed -n 's/^colo=//p')
    fs egress_country "$loc"; fs egress_cf_colo "$colo"
    fs egress_ip_family "$(printf '%s\n' "$tr" | sed -n 's/^ip=//p' | awk '{print (index($0,":")?"ipv6":"ipv4")}')"
    sum "Egress (Cloudflare)" "${loc:-?} / ${colo:-?}"
  fi
  sum "Network" "iface ${defif:-?}, MTU ${mtus:-?}, IPv6 route $( [ $v6route = 1 ] && echo yes || echo no), DNS $(printf "%s " $ns)"
  obj
}

s_net_latency() {
  [ "${PROBE_NET:-0}" = 1 ] || { fs skipped "disabled"; obj; return; }
  have curl || { fs skipped "no curl"; obj; return; }
  local items="" url i out save code dns ip ver cons="" tlss="" ttfbs="" tots=""
  for url in https://github.com/robots.txt https://ghcr.io/v2/ https://registry.npmjs.org/-/ping https://pypi.org/robots.txt; do
    cons="" tlss="" ttfbs="" tots="" dns="" code="" ip="" ver=""
    for i in 1 2 3; do
      out=$(to 8 curl -sS -o /dev/null --max-time 6 -w '%{http_code} %{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total} %{remote_ip} %{http_version}' "$url" 2>/dev/null)
      set -- $out
      [ $# -ge 6 ] || continue
      code=$1; ip=${7:-}; ver=${8:-}
      [ $i = 1 ] && dns=$(ms_of "$2")
      cons="$cons $(awk -v a="$3" -v b="$2" 'BEGIN{printf "%d", (a-b)*1000+0.5}')"
      tlss="$tlss $(awk -v a="$4" -v b="$3" 'BEGIN{printf "%d", (a-b)*1000+0.5}')"
      ttfbs="$ttfbs $(ms_of "$5")"
      tots="$tots $(ms_of "$6")"
    done
    save=$O; O=""
    fs url "$url"; fs http "$code"; fs http_version "$ver"
    case $ip in *:*) fs ip_family ipv6 ;; '') fs ip_family "" ;; *) fs ip_family ipv4 ;; esac
    fn samples "$(echo $tots | wc -w | tr -d ' ')"
    fn dns_first_ms "$dns"
    fn connect_min_ms "$(printf '%s\n' $cons | sort -n | head -n 1)"
    fn tls_min_ms "$(printf '%s\n' $tlss | sort -n | head -n 1)"
    fn ttfb_median_ms "$(printf '%s\n' $ttfbs | sort -n | awk '{a[NR]=$1} END{if(NR) print a[int((NR+1)/2)]}')"
    fn total_median_ms "$(printf '%s\n' $tots | sort -n | awk '{a[NR]=$1} END{if(NR) print a[int((NR+1)/2)]}')"
    items="${items:+$items,}$(obj)"; O=$save
    sum "Latency $(echo "$url" | sed 's|https://||; s|/.*||')" "connect $(printf '%s\n' $cons | sort -n | head -n 1) ms, TTFB $(printf '%s\n' $ttfbs | sort -n | awk '{a[NR]=$1} END{if(NR) print a[int((NR+1)/2)]}') ms (HTTP $code)"
  done
  fr targets "[$items]"
  obj
}

s_timing() {
  local t0=${PROBE_T0_MS:-} jt0=${PROBE_JOB_T0_MS:-} wpid lpid ws ls bt=""
  fn probe_start_ms "$t0"
  case $jt0 in *[!0-9]*|'') jt0="" ;; esac
  fn job_first_step_ms "$jt0"
  [ -n "$jt0" ] && [ -n "$t0" ] && fn first_step_to_probe_ms $((t0 - jt0))
  if [ "$OS_KIND" = linux ]; then
    bt=$(sed -n 's/^btime //p' /proc/stat)
    fn boot_ms "$( [ -n "$bt" ] && echo $((bt * 1000)))"
    [ -n "$bt" ] && [ -n "$t0" ] && fn boot_to_probe_ms $((t0 - bt * 1000))
  fi
  wpid=$(worker_pid); lpid=$(listener_pid)
  fb worker_found "$( [ -n "$wpid" ] && echo 1)"
  ws=""; ls=""
  [ -n "$wpid" ] && ws=$(start_ms "$wpid")
  [ -n "$lpid" ] && ls=$(start_ms "$lpid")
  fn worker_start_ms "$ws"
  fn listener_start_ms "$ls"
  [ -n "$ws" ] && [ -n "$t0" ] && fn worker_to_probe_ms $((t0 - ws))
  [ -n "$ws" ] && [ -n "$jt0" ] && fn worker_to_first_step_ms $((jt0 - ws))
  [ -n "$ls" ] && [ -n "$ws" ] && fn listener_to_worker_ms $((ws - ls))
  [ -n "$bt" ] && [ -n "$ls" ] && fn boot_to_listener_ms $((ls - bt * 1000))
  [ -n "$ws" ] && [ -n "$jt0" ] && sum "Worker start to first step" "$((jt0 - ws)) ms"
  [ -n "$ls" ] && [ -n "${bt:-}" ] && sum "Boot to runner listener" "$((ls - bt * 1000)) ms"
  obj
}

s_runner() {
  local root ver wl rl wd n others acts tmpn sudo nproc_lim
  fs user "$(id -un 2>/dev/null)"
  fn uid "$(id -u 2>/dev/null)"
  fs groups "$(id -Gn 2>/dev/null)"
  fs home "${HOME:-}"
  fs shell "${SHELL:-}"
  fs umask "$(umask)"
  fs ulimit_nofile "$(ulimit -n 2>/dev/null)"
  # dash has no "ulimit -u". Linux gives the same soft limit in /proc.
  nproc_lim=$(ulimit -u 2>/dev/null)
  [ -n "$nproc_lim" ] || nproc_lim=$(awk '/^Max processes/{print $3}' /proc/self/limits 2>/dev/null)
  fs ulimit_nproc "$nproc_lim"
  fs ulimit_stack_kb "$(ulimit -s 2>/dev/null)"
  # sudo -n never asks for a password. It only runs "true".
  if [ "$(id -u 2>/dev/null)" = 0 ]; then sudo=root
  elif have sudo; then
    if to 5 sudo -n true >/dev/null 2>&1 </dev/null; then sudo=passwordless; else sudo="needs a password or denied"; fi
  else sudo="not installed"; fi
  fs sudo "$sudo"
  root=$(runner_root)
  fs root "$root"
  ver=""
  if [ -n "$root" ] && [ -x "$root/bin/Runner.Listener" ]; then
    ver=$(to 10 "$root/bin/Runner.Listener" --version 2>/dev/null </dev/null | head -n 1 | tr -d '\r')
  fi
  fs version "$ver"
  if [ -n "$root" ]; then
    # .runner exists for a runner with a configuration file. A JIT runner
    # has none. Only the ephemeral flag is read. .credentials is never read.
    fb config_file "$( [ -f "$root/.runner" ] && echo 1)"
    fs ephemeral "$(sed -n 's/.*"ephemeral"[[:space:]]*:[[:space:]]*\([a-z]*\).*/\1/p' "$root/.runner" 2>/dev/null | head -n 1)"
    wl=$(ls "$root/_diag"/Worker_*.log 2>/dev/null | wc -l | tr -d ' ')
    rl=$(ls "$root/_diag"/Runner_*.log 2>/dev/null | wc -l | tr -d ' ')
    fn diag_worker_logs "$wl"
    fn diag_runner_logs "$rl"
  fi
  # Signs of reuse: leftover work folders of other repositories, and
  # cached actions from earlier jobs.
  if [ -n "${RUNNER_WORKSPACE:-}" ]; then
    wd=$(dirname "$RUNNER_WORKSPACE")
    fs work_dir "$wd"
    others=0
    for n in "$wd"/*; do
      [ -d "$n" ] || continue
      case $(basename "$n") in _*|"$(basename "$RUNNER_WORKSPACE")") ;; *) others=$((others + 1)) ;; esac
    done
    fn other_workspaces "$others"
    acts=$(ls -d "$wd/_actions"/*/* 2>/dev/null | wc -l | tr -d ' ')
    fn cached_action_repos "$acts"
  fi
  tmpn=$(ls -A /tmp 2>/dev/null | wc -l | tr -d ' ')
  fn tmp_entries "$tmpn"
  sum "Runner" "${ver:-version ?}, user $(id -un 2>/dev/null) (uid $(id -u 2>/dev/null)), sudo: $sudo"
  [ -n "$root" ] && sum "Runner logs (reuse sign)" "$wl worker logs, $rl runner logs in _diag"
  obj
}

s_virt() {
  local v c kvm=0 kvmrw=0 nested f
  if have systemd-detect-virt; then
    v=$(to 5 systemd-detect-virt --vm 2>/dev/null)
    c=$(to 5 systemd-detect-virt --container 2>/dev/null)
    fs vm "$v"; fs container "$c"
  fi
  if [ "$OS_KIND" = linux ]; then
    for f in sys_vendor product_name product_family product_version bios_vendor bios_version board_vendor board_name chassis_vendor; do
      fs "dmi_$f" "$(rd "/sys/class/dmi/id/$f")"
    done
    [ -e /dev/kvm ] && kvm=1
    [ -r /dev/kvm ] && [ -w /dev/kvm ] && kvmrw=1
    fb dev_kvm "$kvm"; fb dev_kvm_rw "$kvmrw"
    nested=$(rd /sys/module/kvm_intel/parameters/nested); [ -n "$nested" ] || nested=$(rd /sys/module/kvm_amd/parameters/nested)
    fs kvm_nested_param "$nested"
    fb dockerenv "$( [ -e /.dockerenv ] && echo 1)"
    fb containerenv "$( [ -e /run/.containerenv ] && echo 1)"
    fs xen "$(rd /sys/hypervisor/type)"
    sum "Virtualization" "${v:-?}$( [ -n "${c:-}" ] && [ "$c" != none ] && echo ", container $c"); DMI $(rd /sys/class/dmi/id/sys_vendor) / $(rd /sys/class/dmi/id/product_name)"
    sum "/dev/kvm" "$( [ $kvm = 1 ] && echo present || echo absent)$( [ $kvmrw = 1 ] && echo ', read-write for the job user')"
  elif [ "$OS_KIND" = macos ]; then
    fs hw_model "$(sc hw.model)"
    fs hv_vmm_present "$(sc kern.hv_vmm_present)"
    sum "Virtualization" "model $(sc hw.model), VMM $(sc kern.hv_vmm_present)"
  fi
  obj
}

# sc KEY: the value of one sysctl key (5 s limit). No text on an error.
sc() { to 5 sysctl -n "$1" 2>/dev/null </dev/null | head -n 1; }

# en_dis TEXT: "enabled" or "disabled" when the text holds that word, else "unknown".
en_dis() {
  case $1 in
    *[Ee]nabled*) echo enabled ;;
    *[Dd]isabled*) echo disabled ;;
    *) echo unknown ;;
  esac
}

# yes_no TEXT: 1 for "Yes", 0 for "No", nothing for other text.
yes_no() {
  case $1 in
    Yes*) echo 1 ;;
    No*) echo 0 ;;
  esac
}

# di_field TEXT NAME: the value of one "NAME: value" line of diskutil text.
di_field() { printf '%s\n' "$1" | sed -n "s/^[[:space:]]*$2:[[:space:]]*//p" | head -n 1; }

# The macOS section. It reads no host name, user name, volume name, UUID or
# serial number. It never calls system_profiler, ioreg, scutil, hostname or id.
s_macos() {
  [ "$OS_KIND" = macos ] || { obj; return; }
  local sip spot spotv vm pgsz free act inact wired comp pin pout sin sout avail
  local di fsp ssd virt blk fv bp brew_kind
  sip=$(to 5 csrutil status 2>/dev/null </dev/null | head -n 3)
  fs sip_status "$(en_dis "$sip")"
  spot=$(to 5 mdutil -s / 2>/dev/null </dev/null | grep -i 'indexing' | head -n 1)
  case $spot in
    *ndexing*isabled*) spotv=disabled ;;
    *ndexing*nabled*) spotv=enabled ;;
    *) spotv=unknown ;;
  esac
  fs spotlight_root "$spotv"
  fn memory_pressure_level "$(sc kern.memorystatus_vm_pressure_level)"
  pgsz=$(sc hw.pagesize)
  fn page_size "$pgsz"
  vm=$(to 5 vm_stat 2>/dev/null </dev/null | awk -F: '
    { v = $2; gsub(/[^0-9]/, "", v); n[$1] = v }
    function g(k) { return (n[k] == "" ? "-" : n[k]) }
    END { printf "%s %s %s %s %s %s %s %s %s", g("Pages free"), g("Pages active"), g("Pages inactive"), g("Pages wired down"), g("Pages occupied by compressor"), g("Pageins"), g("Pageouts"), g("Swapins"), g("Swapouts") }')
  # shellcheck disable=SC2086
  set -- $vm
  free=${1:-}; act=${2:-}; inact=${3:-}; wired=${4:-}; comp=${5:-}
  pin=${6:-}; pout=${7:-}; sin=${8:-}; sout=${9:-}
  fn pages_free "$free"; fn pages_active "$act"; fn pages_inactive "$inact"
  fn pages_wired "$wired"; fn pages_compressed "$comp"
  fn pageins "$pin"; fn pageouts "$pout"; fn swapins "$sin"; fn swapouts "$sout"
  avail=""
  case "$free$inact$pgsz" in
    *[!0-9]*) ;;
    *) if [ -n "$free" ] && [ -n "$inact" ] && [ -n "$pgsz" ]; then avail=$(( (free + inact) * pgsz / 1048576 )); fi ;;
  esac
  fn mem_available_mb "$avail"
  fn rosetta_translated "$(sc sysctl.proc_translated)"
  fb rosetta_installed "$( [ -e /Library/Apple/usr/libexec/oah/libRosettaRuntime ] && echo 1)"
  di=$(to 10 diskutil info / 2>/dev/null </dev/null)
  fsp=$(di_field "$di" 'File System Personality')
  ssd=$(yes_no "$(di_field "$di" 'Solid State')")
  virt=$(yes_no "$(di_field "$di" 'Virtual')")
  blk=$(di_field "$di" 'Device Block Size' | sed -n 's/^\([0-9][0-9]*\).*/\1/p')
  fv=$(yes_no "$(di_field "$di" 'FileVault')")
  fs root_fs_personality "$fsp" 64
  fn root_solid_state "$ssd"
  fn root_virtual "$virt"
  fn root_block_size "$blk"
  fn root_encrypted "$fv"
  fn ram_disks "$(to 10 hdiutil info 2>/dev/null </dev/null | grep -c 'ram://')"
  fn softwareupdate_auto_check "$(to 5 defaults read /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled 2>/dev/null </dev/null | head -n 1)"
  fn timemachine_auto_backup "$(to 5 defaults read /Library/Preferences/com.apple.TimeMachine AutoBackup 2>/dev/null </dev/null | head -n 1)"
  brew_kind=none
  if have brew; then
    bp=$(to 20 brew --prefix 2>/dev/null </dev/null | head -n 1)
    case $bp in
      /opt/homebrew) brew_kind=opt_homebrew ;;
      /usr/local) brew_kind=usr_local ;;
      *) brew_kind=other ;;
    esac
    fs brew_version "$(to 20 brew --version 2>/dev/null </dev/null | sed -n '/^Homebrew /{p;q;}' | cut -c1-60)"
  else
    fs brew_version ""
  fi
  fs brew_prefix_kind "$brew_kind"
  fs xcode_version "$(to 15 xcodebuild -version 2>/dev/null </dev/null | sed -n '/^Xcode /{p;q;}' | cut -c1-60)" 60
  fs hw_model "$(sc hw.model)" 64
  fn perflevel0_cpus "$(sc hw.perflevel0.physicalcpu)"
  fn perflevel1_cpus "$(sc hw.perflevel1.physicalcpu)"
  fn cachelinesize "$(sc hw.cachelinesize)"
  fn l2cachesize "$(sc hw.l2cachesize)"
  sum "macOS" "SIP $(en_dis "$sip"), Spotlight on /: $spotv, memory available ${avail:-?} MiB"
  obj
}

s_gpu() {
  local l n=0 nv
  if have lspci; then
    l=$(to 8 lspci 2>/dev/null | grep -i -E 'vga|3d controller|display|nvidia|amd/ati' | head -n 8)
    fr pci "$(IFS='
'; ja $l)"
  fi
  if have nvidia-smi; then
    nv=$(to 15 nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader 2>/dev/null | head -n 8)
    fs nvidia_smi "$nv"
    [ -n "$nv" ] && sum "GPU" "$nv"
  fi
  fb dev_nvidia0 "$( [ -e /dev/nvidia0 ] && echo 1)"
  n=$(ls /dev/dri/renderD* 2>/dev/null | wc -l | tr -d ' ')
  fn dri_render_nodes "$n"
  if [ "$OS_KIND" = macos ]; then
    fs macos_gpu "$(to 20 system_profiler SPDisplaysDataType 2>/dev/null | sed -n 's/.*Chipset Model: //p' | head -n 2 | tr '\n' ';')"
  fi
  obj
}

# daemon_json_val KEY FILE: read a top-level string or boolean from daemon.json.
daemon_json_val() {
  local key=$1 file=$2
  [ -r "$file" ] || return 0
  if have python3; then
    python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1]))
v=d.get(sys.argv[2])
if isinstance(v, bool): print("true" if v else "false")
elif isinstance(v, str): print(v)' "$file" "$key" 2>/dev/null
  elif have jq; then
    jq -r --arg k "$key" 'if has($k) and ((.[$k]|type)=="boolean" or (.[$k]|type)=="string") then .[$k] else empty end' "$file" 2>/dev/null
  else
    tr -d '\n\r' < "$file" 2>/dev/null | sed -E -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*(\"([^\"]*)\"|true|false).*/\\1/p" | sed 's/^"//; s/"$//'
  fi
}

s_containers() {
  local info log_driver="" uproxy=""
  if have docker; then
    fs docker_client "$(to 10 docker version --format '{{.Client.Version}}' 2>/dev/null </dev/null)"
    fs docker_server "$(to 10 docker version --format '{{.Server.Version}}' 2>/dev/null </dev/null)"
    info=$(to 10 docker info --format '{{.Driver}}|{{.CgroupDriver}}|{{.CgroupVersion}}|{{.DockerRootDir}}|{{.NCPU}}|{{.MemTotal}}|{{.Images}}|{{.Containers}}|{{range .RegistryConfig.Mirrors}}{{.}} {{end}}|{{.SecurityOptions}}|{{.LoggingDriver}}' 2>/dev/null </dev/null)
    if [ -n "$info" ]; then
      local IFS='|'
      set -- $info
      unset IFS
      fs storage_driver "${1:-}"; fs cgroup_driver "${2:-}"; fs cgroup_version "${3:-}"; fs root_dir "${4:-}"
      fn ncpu "${5:-}"; [ -n "${6:-}" ] && fn mem_mb $((${6:-0} / 1048576))
      fn images "${7:-}"; fn containers "${8:-}"
      # Strip any user:password@ part of a mirror URL.
      fs mirrors "$(printf '%s' "${9:-}" | sed 's#//[^/@ ]*@#//#g')"
      fs security_options "${10:-}"
      log_driver=${11:-}
    fi
    fs buildx "$(line1 docker buildx version)"
    fs compose "$(line1 docker compose version --short)"
    sum "Docker" "server $(to 10 docker version --format '{{.Server.Version}}' 2>/dev/null </dev/null || echo 'no access'), buildx $(line1 docker buildx version | awk '{print $2}'), images ${7:-?}"
  else
    sum "Docker" "not installed"
  fi
  [ -n "$log_driver" ] || log_driver=$(daemon_json_val "log-driver" /etc/docker/daemon.json)
  fs docker_log_driver "$log_driver"
  uproxy=$(daemon_json_val "userland-proxy" /etc/docker/daemon.json)
  case $uproxy in
    true) fr docker_userland_proxy true ;;
    false) fr docker_userland_proxy false ;;
    *) fr docker_userland_proxy null ;;
  esac
  local t
  for t in docker-compose podman buildah skopeo containerd runc crun nerdctl qemu-img; do
    if have "$t"; then fs "$t" "$(line1 "$t" --version)"; else fs "$t" ""; fi
  done
  fn binfmt_qemu "$(ls /proc/sys/fs/binfmt_misc/qemu-* 2>/dev/null | wc -l | tr -d ' ')"
  obj
}

s_toolchains() {
  local spec name cmd v
  # Run the version commands in "/" and stop toolchain downloads. A
  # go.mod, rust-toolchain.toml or packageManager field in the workspace
  # can make go, rustup or corepack download a toolchain.
  cd / || true
  export GOTOOLCHAIN=local COREPACK_ENABLE_NETWORK=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0
  export DOTNET_NOLOGO=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
  # name|command. A command with "@" is not run: the tool can be slow or
  # can download files (gradle, bazel, az). Only its path is recorded.
  for spec in "node|node --version" "npm|npm --version" "yarn|yarn --version" "pnpm|pnpm --version" "deno|deno --version" "bun|bun --version" \
    "python3|python3 --version" "python|python --version" "pip3|pip3 --version" "uv|uv --version" "conda|@conda" \
    "go|go version" "java|java -version" "javac|javac -version" "mvn|@mvn" "gradle|@gradle" "sbt|@sbt" \
    "rustc|rustc --version" "cargo|cargo --version" "rustup|rustup --version" \
    "gcc|gcc --version" "g++|g++ --version" "clang|clang --version" "cmake|cmake --version" "make|make --version" "ninja|ninja --version" "bazel|@bazel" \
    "dotnet|dotnet --version" "ruby|ruby --version" "php|php --version" "perl|perl -e print+\$^V" "swift|swift --version" "xcodebuild|xcodebuild -version" \
    "git|git --version" "git-lfs|git-lfs --version" "gh|gh --version" "jq|jq --version" "yq|yq --version" "zstd|zstd --version" "pigz|pigz --version" \
    "aws|@aws" "gcloud|@gcloud" "az|@az" "kubectl|@kubectl" "helm|helm version --short" "terraform|terraform version" "packer|packer version" \
    "pwsh|pwsh --version" "brew|@brew" "snap|@snap" "apt-get|@apt-get" "dnf|@dnf" "apk|@apk"; do
    name=${spec%%|*}; cmd=${spec#*|}
    if ! have "$name"; then fs "$name" ""; continue; fi
    case $cmd in
      @*) fs "$name" "present: $(command -v "$name")" ;;
      *) v=$(line1 $cmd); fs "$name" "$v" ;;
    esac
  done
  sum "Toolchains" "node $(line1 node --version 2>/dev/null), $(line1 python3 --version 2>/dev/null), $(line1 go version 2>/dev/null | awk '{print $3}'), java $(line1 java -version 2>/dev/null | awk -F'"' '{print $2}'), $(line1 rustc --version 2>/dev/null | awk '{print $1, $2}')"
  obj
}

s_toolcache() {
  local d=${RUNNER_TOOL_CACHE:-${AGENT_TOOLSDIRECTORY:-}} t items="" vers kb save
  [ -n "$d" ] || { [ -d /opt/hostedtoolcache ] && d=/opt/hostedtoolcache; }
  fs dir "$d"
  if [ -n "$d" ] && [ -d "$d" ]; then
    for t in "$d"/*; do
      [ -d "$t" ] || continue
      vers=$(ls "$t" 2>/dev/null | sed '/\.complete$/d' | head -n 20)
      save=$O; O=""
      fs tool "$(basename "$t")"; fr versions "$(ja $vers)"
      items="${items:+$items,}$(obj)"; O=$save
    done
    fr tools "[$items]"
    kb=$(to 30 du -sk "$d" 2>/dev/null | awk '{print $1}')
    if [ -n "$kb" ]; then fn size_mb "$(mib "$kb")"; else fn size_mb ""; fs size_note "du timed out or failed"; fi
    sum "Tool cache" "$d, $( [ -n "$kb" ] && echo "$(mib "$kb") MiB" || echo 'size ?'), $(ls "$d" 2>/dev/null | wc -l | tr -d ' ') tools"
  else
    sum "Tool cache" "none"
  fi
  obj
}

s_packages() {
  local hosts timers="" u
  if have dpkg-query; then fn dpkg "$(to 15 dpkg-query -f '.\n' -W 2>/dev/null | wc -l | tr -d ' ')"; fi
  if have rpm; then fn rpm "$(to 15 rpm -qa 2>/dev/null | wc -l | tr -d ' ')"; fi
  if have apk; then fn apk "$(to 15 apk info 2>/dev/null | wc -l | tr -d ' ')"; fi
  if [ -d /etc/apt ]; then
    # The mirror hosts only, without any user:password@ part.
    hosts=$(cat /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null \
      | grep -E '^(deb |URIs:)' | grep -o -E '[a-z]+://[^ ]+' | sed -E 's#^[a-z]+://([^/@]*@)?([^/:]+).*#\2#' | sort -u | head -n 15)
    fr apt_hosts "$(ja $hosts)"
    sum "APT mirrors" "$(printf "%s " $hosts)"
  fi
  if have systemctl; then
    for u in apt-daily.timer apt-daily-upgrade.timer man-db.timer plocate-updatedb.timer snapd.service unattended-upgrades.service; do
      if [ "$(to 5 systemctl is-active "$u" 2>/dev/null)" = active ]; then
        timers="${timers:+$timers }$u"
      fi
    done
  fi
  fr apt_timers_active "$(ja $timers)"
  obj
}

s_clock() {
  local ct
  if [ "$OS_KIND" = linux ]; then
    fs clocksource "$(rd /sys/devices/system/clocksource/clocksource0/current_clocksource)"
    fs clocksources "$(rd /sys/devices/system/clocksource/clocksource0/available_clocksource)"
  fi
  if have timedatectl; then
    fs ntp_synchronized "$(to 5 timedatectl show -p NTPSynchronized --value 2>/dev/null)"
  fi
  if have chronyc; then
    ct=$(to 5 chronyc -n tracking 2>/dev/null)
    fs chrony_reference "$(printf '%s\n' "$ct" | sed -n 's/^Reference ID[[:space:]]*: //p')"
    fs chrony_system_time "$(printf '%s\n' "$ct" | sed -n 's/^System time[[:space:]]*: //p')"
    fs chrony_stratum "$(printf '%s\n' "$ct" | sed -n 's/^Stratum[[:space:]]*: //p')"
  fi
  obj
}

# env_names: the names of the exported variables, one for each line, sorted.
# awk reads them from ENVIRON, so a value with a new line does not matter.
env_names() {
  awk 'BEGIN { for (k in ENVIRON) print k }' </dev/null | LC_ALL=C sort | grep -E '^[A-Za-z_][A-Za-z0-9_]*$'
}

# allowed NAME VALUE: exit 0 when the value of a non-GITHUB_ variable can
# go to the output.
allowed() {
  case $1 in
    RUNNER_OS|RUNNER_ARCH|RUNNER_NAME|RUNNER_ENVIRONMENT|RUNNER_TEMP|RUNNER_TOOL_CACHE|RUNNER_WORKSPACE|RUNNER_DEBUG|ImageOS|ImageVersion|AGENT_TOOLSDIRECTORY|CI|HOME|SHELL|USER|LANG|LC_ALL|TZ|PATH|DEBIAN_FRONTEND|XDG_RUNTIME_DIR|ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE|ACTIONS_CACHE_SERVICE_V2) return 0 ;;
  esac
  # A *_HOME or *_ROOT variable with a path value.
  case $1 in
    *_HOME|*_HOME_*|*_ROOT) case $2 in /*|[A-Za-z]:\\*) return 0 ;; esac ;;
  esac
  return 1
}

s_env() {
  local n v gh="" other="" names="" sens="" url
  for n in $(env_names); do
    case $n in PROBE_*|BASH_FUNC_*|_) continue ;; esac
    eval "v=\${$n-}"
    names="${names:+$names,}$(q "$n" 120)"
    if sensitive "$n"; then
      sens="${sens:+$sens,}$(q "$n" 120)"
      continue
    fi
    case $n in
      GITHUB_*) gh="${gh:+$gh,}$(q "$n"):$(q "$v" 400)" ;;
      *) if allowed "$n" "$v"; then other="${other:+$other,}$(q "$n"):$(q "$v" 2000)"; fi ;;
    esac
  done
  fr names "[$names]"
  fr sensitive_names "[$sens]"
  fr github_values "{$gh}"
  fr allowed_values "{$other}"
  # The cache service: presence and host name only, never a token.
  for n in ACTIONS_CACHE_URL ACTIONS_RESULTS_URL ACTIONS_RUNTIME_URL ACTIONS_ID_TOKEN_REQUEST_URL; do
    eval "url=\${$n-}"
    fb "${n}_set" "$( [ -n "$url" ] && echo 1)"
  done
  fs actions_info_from_node "${PROBE_CACHE_INFO:-}"
  sum "Cache service (node step)" "${PROBE_CACHE_INFO:-not collected}"
  sum "Env names" "$(env_names | grep -c -v -E '^(PROBE_|BASH_FUNC_|_$)' | tr -d ' ') names, $(printf '%s' "$sens" | tr ',' '\n' | grep -c . | tr -d ' ') sensitive"
  obj
}

SECTIONS="meta:5 timing:10 os:30 cpu:20 memory:20 cgroup:10 disk:30 tmpfs:10 virt:15 macos:30 runner:30 env:20 clock:10 network:30 gpu:30 containers:60 toolchains:180 toolcache:45 packages:30 net_latency:150 disk_test:150"

# ---------- Main ----------

# run_section NAME LIMIT: run one section in a child process.
run_section() {
  local name=$1 lim=$2 part="$PROBE_WORK/part.$1" t0 t1 rc
  t0=$(now_ms)
  to "$lim" "$PROBE_SH" "$SELF" --section "$name" > "$part" 2> "$PROBE_WORK/err.$name" </dev/null
  rc=$?
  t1=$(now_ms)
  TIMINGS="${TIMINGS:+$TIMINGS,}\"$name\":$((t1 - t0))"
  if [ $rc != 0 ] || [ ! -s "$part" ] || ! valid_json "$part"; then
    case $rc in 124|137|142) ERRORS="${ERRORS:+$ERRORS,}\"$name\":\"timeout after $lim s\"" ;;
      *) ERRORS="${ERRORS:+$ERRORS,}\"$name\":$(q "exit $rc: $(tail -n 2 "$PROBE_WORK/err.$name" 2>/dev/null)" 300)" ;; esac
    printf '{"error":true}' > "$part"
  fi
}

# valid_json FILE: exit 0 when the file is valid JSON, or when no checker exists.
valid_json() {
  if have python3; then python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" 2>/dev/null
  elif have jq; then jq -e . "$1" >/dev/null 2>&1
  else case $(head -c 1 "$1") in '{') return 0 ;; *) return 1 ;; esac
  fi
}

# redact FILE: replace token patterns and the values of sensitive variables.
redact() {
  local f=$1 n v tmp="$1.tmp"
  for n in $(env_names); do
    sensitive "$n" || continue
    eval "v=\${$n-}"
    [ ${#v} -ge 8 ] || continue
    # A file path (for example SSH_AUTH_SOCK) is not a secret.
    case $v in /*) continue ;; esac
    # Replace the value with awk (no regular expression; index() only).
    V="$v" awk 'BEGIN { v = ENVIRON["V"] } { while ((i = index($0, v)) > 0) $0 = substr($0, 1, i - 1) "[redacted]" substr($0, i + length(v)); print }' "$f" > "$tmp" && mv "$tmp" "$f"
  done
  sed -E -e 's/gh[pousr]_[A-Za-z0-9]{20,}/[redacted]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/[redacted]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/[redacted]/g' \
    -e 's/(AKIA|ASIA)[A-Z0-9]{16}/[redacted]/g' "$f" > "$tmp" && mv "$tmp" "$f"
}

main() {
  local out="" spec name lim total_t0 budget=420 slug f sumf elapsed
  PROBE_T0_MS=${PROBE_T0_MS:-$(now_ms)}
  total_t0=$PROBE_T0_MS
  : "${PROBE_DISK_TEST:=1}" "${PROBE_DISK_MB:=256}" "${PROBE_NET:=1}" "${PROBE_EGRESS_GEO:=0}"
  while [ $# -gt 0 ]; do
    case $1 in
      --out) out=$2; shift ;;
      --label) PROBE_LABEL=$2; shift ;;
      --platform) PROBE_PLATFORM=$2; shift ;;
      --no-disk-test) PROBE_DISK_TEST=0 ;;
      --disk-mb) PROBE_DISK_MB=$2; shift ;;
      --no-net) PROBE_NET=0 ;;
      --egress-geo) PROBE_EGRESS_GEO=1 ;;
      --budget) budget=$2; shift ;;
      --verbose) PROBE_VERBOSE=1 ;;
      -h|--help) sed -n '3,32p' "$SELF"; exit 0 ;;
      *) echo "probe.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
  done
  case $PROBE_DISK_MB in ''|*[!0-9]*) PROBE_DISK_MB=256 ;; esac
  [ "$PROBE_DISK_MB" -le 2048 ] || PROBE_DISK_MB=2048
  [ -n "$out" ] || out="${RUNNER_TEMP:-.}/runner-probe"
  mkdir -p "$out" || exit 0
  PROBE_WORK=$(mktemp -d "$out/.work.XXXXXX") || exit 0
  export PROBE_T0_MS PROBE_WORK PROBE_DISK_TEST PROBE_DISK_MB PROBE_NET PROBE_EGRESS_GEO
  export PROBE_LABEL="${PROBE_LABEL:-}" PROBE_PLATFORM="${PROBE_PLATFORM:-}"
  PROBE_CLOCK_RES=$(clock_res)
  export PROBE_CLOCK_RES
  TIMINGS="" ERRORS=""
  for spec in $SECTIONS; do
    name=${spec%%:*}; lim=${spec#*:}
    elapsed=$((($(now_ms) - total_t0) / 1000))
    if [ $elapsed -ge "$budget" ]; then
      ERRORS="${ERRORS:+$ERRORS,}\"$name\":\"skipped: budget of $budget s used\""
      printf '{"error":true}' > "$PROBE_WORK/part.$name"
      continue
    fi
    [ $((elapsed + lim)) -le "$budget" ] || lim=$((budget - elapsed))
    run_section "$name" "$lim"
  done

  slug=$(printf '%s' "${PROBE_PLATFORM:+$PROBE_PLATFORM-}${PROBE_LABEL:-$(uname -n)}" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-80)
  [ -n "${GITHUB_RUN_ATTEMPT:-}" ] && slug="$slug-a$GITHUB_RUN_ATTEMPT"
  f="$out/runner-probe-$slug.json"
  {
    printf '{"schema":"%s","probe_version":%s' "$PROBE_SCHEMA" "$PROBE_VERSION"
    for spec in $SECTIONS; do
      name=${spec%%:*}
      printf ',"%s":' "$name"
      cat "$PROBE_WORK/part.$name"
    done
  } > "$f"
  redact "$f"
  local nred
  nred=$(grep -o '\[redacted\]' "$f" | wc -l | tr -d ' ')
  printf ',"probe":{"total_ms":%s,"redactions":%s,"section_ms":{%s},"errors":{%s}}}\n' \
    "$(($(now_ms) - total_t0))" "$nred" "$TIMINGS" "$ERRORS" >> "$f"
  valid_json "$f" || echo "probe.sh: warning: the output is not valid JSON" >&2

  # The summary.
  sumf="$out/runner-probe-$slug.md"
  local tab=$PROBE_TAB
  {
    printf '%s\n' "### Runner probe: ${PROBE_PLATFORM:-} ${PROBE_LABEL:-$(uname -n)}"
    echo
    echo "| Item | Value |"
    echo "| --- | --- |"
    for spec in $SECTIONS; do
      name=${spec%%:*}
      [ -f "$PROBE_WORK/sum.$name" ] || continue
      sed "s/|/\\\\|/g; s/$tab/ | /; s/^/| /; s/\$/ |/" "$PROBE_WORK/sum.$name"
    done
    printf '%s\n' "| Probe | $(($(now_ms) - total_t0)) ms, $(wc -c < "$f" | tr -d ' ') bytes of JSON, $nred redactions |"
    [ -n "$ERRORS" ] && printf '%s\n' "| Section errors | $(printf '%s' "$ERRORS" | sed 's/|/\\|/g') |"
  } > "$sumf"
  redact "$sumf"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$sumf" >> "$GITHUB_STEP_SUMMARY" 2>/dev/null
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { printf '%s\n' "json=$f" "summary=$sumf" "slug=$slug"; } >> "$GITHUB_OUTPUT"
  fi
  rm -rf "$PROBE_WORK"
  if [ "${PROBE_VERBOSE:-0}" = 1 ]; then
    printf '%s\n' "runner-probe: $f ($(wc -c < "$f" | tr -d ' ') bytes, $(($(now_ms) - total_t0)) ms)"
  else
    echo "runner-probe: done ($(wc -c < "$f" | tr -d ' ') bytes, $(($(now_ms) - total_t0)) ms)"
  fi
  exit 0
}

if [ "${1:-}" = --section ]; then
  SECTION=$2
  case " $SECTIONS " in *" $2:"*) "s_$2" ;; *) echo "unknown section $2" >&2; exit 2 ;; esac
  exit 0
fi
main "$@"
