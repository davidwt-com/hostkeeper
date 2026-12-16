#!/usr/bin/env bash
# Read-only survey of the host's state, with a verdict on how much of a host
# restore is needed. Safe for an agent to run: it only runs plain,
# non-privileged commands (plus the wrapper's NOPASSWD probe) and prints
# facts, never file contents or secrets.
#
#   ./restore-survey.sh --baseline [--force]   save facts while the host is healthy
#   ./restore-survey.sh                        compare against the newest baseline
#   ./restore-survey.sh --against FILE         compare against FILE instead
#   ./restore-survey.sh --compare BASE CUR     offline: compare two facts files
#
# Baselines live in archive/<YYYY-MM-DD>/survey-baseline.txt (gitignored).

set -euo pipefail
cd "$(dirname "$0")"

usage() {
  echo "usage: $0 [--baseline [--force] | --against FILE | --compare BASE CUR]" >&2
  exit 1
}

# Facts that change on any reboot or renumbering. They are shown for
# information but must not turn a same-disk host into PARTIAL.
VOLATILE_KEYS=(uptime ipv4 ipv6 kernel)

# fact <file> <key>: the value of "key: value", empty if absent.
fact() { sed -n "s/^$2: //p" "$1" 2>/dev/null | head -n1; }

# num <file> <key>: the fact as a plain decimal number (leading zeros
# dropped), or nothing when it is not one. Fact values come from the host or
# a baseline saved from it, and bash arithmetic (`$(( ))`, `[[ -gt ]]`)
# evaluates its operands as expressions: an array subscript there runs a
# command substitution, an empty value is a syntax error, and 08 is a bad
# octal number. So only what this prints may ever reach arithmetic; at most
# 15 digits, so even ten times it (the FRESH test) cannot overflow. The
# digits are spelled out, not a range: under a UTF-8 locale [0-9] can match
# other scripts' digits (U+0663), which arithmetic then rejects.
num() {
  local v
  v="$(fact "$1" "$2")"
  [[ "$v" =~ ^[0123456789]{1,15}$ ]] || return 0
  printf '%s' "$((10#$v))"
}

# strip_controls: stdin to stdout without control characters other than tab
# and newline (C0 and DEL): the host's facts are printed to the operator's or
# agent's terminal and saved as baselines, and must not carry escape
# sequences into either.
strip_controls() { LC_ALL=C tr -d '\000-\010\013-\037\177'; }

is_volatile() {
  local k
  for k in "${VOLATILE_KEYS[@]}"; do [[ "$k" == "$1" ]] && return 0; done
  return 1
}

PREREQS='next: manual prerequisites before any restore (see the README):
  1. Create the operator sudo user with the OLD username and OLD UID and
     install their SSH key (a fresh VPS usually offers only root + password).
  2. Point the ~/.ssh/config HostName for SSH_ALIAS at the new address and
     clear its stale known_hosts entry.
  3. Install rsync on the host: apt-get install rsync
  Then re-run ./restore-survey.sh.'

RESTORE_HINT='  ./restore-host-backup.sh archive/<date>/<archive>
  (phases, in order: apt accounts sbin etc home root cron projects services;
  add phase names after the archive to run only some of them)'

# survey_verdict <base-file> <cur-file>
# Precedence: UNREACHABLE, UNKNOWN, OTHER-DISTRIBUTION, CROSS-RELEASE,
# SAME-DISK, FRESH, PARTIAL.
survey_verdict() {
  local base="$1" cur="$2" k key cm bm cpk bpk
  local -a diffs=() info=()

  if [[ "$(fact "$cur" reachable)" != "yes" ]]; then
    echo "verdict: UNREACHABLE"
    echo "The connection to the host failed."
    echo "$PREREQS"
    return 0
  fi
  if [[ ! -f "$base" ]]; then
    echo "verdict: UNKNOWN"
    echo "next: no baseline found. Compare the facts above by hand, and capture"
    echo "  a baseline while the host is healthy: ./restore-survey.sh --baseline"
    return 0
  fi

  # Every key in the baseline, so a fact missing from cur counts as differing.
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    [[ "$(fact "$base" "$key")" == "$(fact "$cur" "$key")" ]] && continue
    if is_volatile "$key"; then info+=("$key"); else diffs+=("$key"); fi
  done < <(sed -n 's/^\([a-z0-9_]*\): .*/\1/p' "$base")

  # The numeric facts, checked (num): one that is not a number leaves its
  # variable empty, and FRESH then cannot hold, so the verdict is PARTIAL.
  cm="$(num "$cur" machine_id_mtime)" bm="$(num "$base" machine_id_mtime)"
  cpk="$(num "$cur" pkg_count)" bpk="$(num "$base" pkg_count)"

  local verdict
  if [[ "$(fact "$cur" os_id)" != "$(fact "$base" os_id)" ]]; then
    verdict=OTHER-DISTRIBUTION
  elif [[ "$(fact "$cur" codename)" != "$(fact "$base" codename)" ]]; then
    verdict=CROSS-RELEASE
  elif [[ "$(fact "$cur" machine_id_mtime)" == "$(fact "$base" machine_id_mtime)" \
       && "$(fact "$cur" accounts)" == "$(fact "$base" accounts)" \
       && "$(fact "$cur" wrapper_present)" == "yes" \
       && "$(fact "$cur" wrapper_grant)" == "yes" ]]; then
    verdict=SAME-DISK
  elif [[ -n "$cm" && -n "$bm" && -n "$cpk" && -n "$bpk" ]] \
       && (( cm > bm )) \
       && [[ "$(fact "$cur" wrapper_present)" == "no" ]] \
       && (( cpk * 10 < bpk * 6 )); then
    # Integer form of pkg_count < 0.6 * baseline.
    verdict=FRESH
  else
    verdict=PARTIAL
  fi

  echo "verdict: $verdict"
  for k in "${diffs[@]}"; do echo "differs: $k"; done
  for k in "${info[@]}"; do echo "info (volatile, ignored): $k"; done

  case "$verdict" in
    SAME-DISK)
      echo "next: nothing to restore. Run the post-move checklist:"
      echo "  DNS records, IP-bound config (config files naming the old address),"
      echo "  then ./check.sh and ./check-detailed.sh." ;;
    FRESH)
      echo "next: fresh install detected. Restore every phase, in order:"
      echo "$RESTORE_HINT" ;;
    PARTIAL)
      echo "next: some state matches, some does not. Run the restore with every"
      echo "  phase offered; phases with nothing to change report 'already done' (or 'incomplete' with what was refused):"
      echo "$RESTORE_HINT" ;;
    CROSS-RELEASE)
      echo "next: same distribution, different release. The runner will use"
      echo "  cross-release mode. Restore every phase, in order:"
      echo "$RESTORE_HINT" ;;
    OTHER-DISTRIBUTION)
      echo "next: restore is refused (different distribution). Use the archive as"
      echo "  reference for a manual rebuild." ;;
  esac
}

# Everything below needs the host; parse arguments first so --compare (and
# bad usage) never open a connection or source .env.
# One mode flag at most (--baseline, --against, --compare), each once: with
# "last one wins", --compare followed by --baseline went live. Two of them,
# in any order, are bad usage, refused here, before anything is sourced.
mode="" baseline_file="" cmp_base="" cmp_cur="" force=0
set_mode() { [[ -z "$mode" ]] || usage; mode=$1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --baseline) set_mode baseline ;;
    --force)    force=1 ;;
    --against)  [[ $# -ge 2 ]] || usage; set_mode against; baseline_file="$2"; shift ;;
    --compare)  [[ $# -ge 3 ]] || usage; set_mode offline; cmp_base="$2"; cmp_cur="$3"; shift 2 ;;
    *) usage ;;
  esac
  shift
done
# --against FILE is the live comparison, against FILE instead of the newest.
if [[ -z "$mode" || "$mode" == against ]]; then mode=compare-live; fi

# Offline: the comparison runs in a subshell and its status is the exit
# status. An error inside it (bash abandons the whole compound command on an
# arithmetic syntax error, say) ends only the subshell, never skips this
# exit, so --compare cannot fall through to the live path below.
if [[ "$mode" == offline ]]; then
  [[ -f "$cmp_cur" ]] || { echo "error: no such facts file: $cmp_cur" >&2; exit 1; }
  rc=0
  ( survey_verdict "$cmp_base" "$cmp_cur" ) || rc=$?
  exit "$rc"
fi

# Refuse an existing same-day baseline before connecting.
today_file="archive/$(date +%F)/survey-baseline.txt"
if [[ "$mode" == baseline && -e "$today_file" && $force -eq 0 ]]; then
  echo "refused: $today_file already exists (use --force to overwrite)" >&2
  exit 1
fi

# Belt and braces, as its own top-level command: whatever cut the offline
# block short, an offline run stops here, before .env is sourced.
[[ "$mode" != offline ]] || exit 1

# shellcheck source=ssh-lib.sh
source ./ssh-lib.sh
: "${REMOTE_MAINT_PATH:?REMOTE_MAINT_PATH is empty in .env — run ./install-local.sh}"

# One ssh call collects everything as "key: value" lines. The body is sent on
# stdin to `bash -s` so no quoting layer mangles it; only the wrapper path is
# injected, expanded locally as fetch-host-backup.sh does.
collect_facts() {
  local script
  script="RM='${REMOTE_MAINT_PATH}'
$(cat <<'REMOTE'
# A non-root ssh user's PATH usually lacks the sbin dirs, where ufw and other
# admin tools live; without this every such probe reports "no". HK_EXTRA_PATH
# is only a test seam: it is never set over ssh, so the default always applies.
PATH="$PATH:${HK_EXTRA_PATH:-/usr/local/sbin:/usr/sbin:/sbin}"
have() { command -v "$1" >/dev/null 2>&1 && echo yes || echo no; }
osr() { ( . /etc/os-release 2>/dev/null; eval "echo \"\${$1:-unknown}\"" ); }
echo "reachable: yes"
echo "os_id: $(osr ID)"
echo "os_pretty: $(osr PRETTY_NAME)"
echo "codename: $(osr VERSION_CODENAME)"
echo "kernel: $(uname -r)"
echo "hostname: $(hostname)"
# First global address on the default route's device; "none" if absent.
for fam in 4 6; do
  dev="$(ip -o -$fam route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  addr=""
  [ -n "$dev" ] && addr="$(ip -o -$fam addr show dev "$dev" scope global 2>/dev/null | awk '{print $4; exit}')"
  echo "ipv$fam: ${addr:-none}"
done
echo "uptime: $(uptime -p 2>/dev/null || uptime)"
echo "machine_id_mtime: $(stat -c %Y /etc/machine-id 2>/dev/null || echo 0)"
if [ -x "$RM" ]; then echo "wrapper_present: yes"; else echo "wrapper_present: no"; fi
grant=no
if [ -x "$RM" ] && sudo -n "$RM" disk >/dev/null 2>&1; then grant=yes; fi
echo "wrapper_grant: $grant"
echo "tool_docker: $(have docker)"
if docker compose version >/dev/null 2>&1; then echo "tool_compose: yes"; else echo "tool_compose: no"; fi
echo "tool_ufw: $(have ufw)"
echo "tool_fail2ban: $(have fail2ban-client)"
echo "tool_rsync: $(have rsync)"
echo "pkg_count: $(dpkg --get-selections 2>/dev/null | awk '$2=="install"' | wc -l)"
echo "accounts: $(getent passwd | awk -F: '$3>=1000 && $3<=59999 {print $1":"$3}' | sort | paste -sd, -)"
names=""
if [ "$grant" = yes ]; then
  names="$(sudo -n "$RM" docker-ps 2>/dev/null | awk 'NR>1 {print $1}' | sort | paste -sd, -)"
fi
echo "containers: ${names:--}"
REMOTE
)"
  hostkeeper_ssh "bash -s" <<<"$script"
}

# A failed connection is a result, not a script error. What the host sent is
# stripped of control characters once, here, before it is printed or saved.
if ! facts="$(collect_facts 2>/dev/null)" || [[ -z "$facts" ]]; then
  facts="reachable: no"
fi
facts="$(printf '%s\n' "$facts" | strip_controls)"

if [[ "$mode" == baseline ]]; then
  if [[ "$(fact <(echo "$facts") reachable)" != "yes" ]]; then
    echo "error: host unreachable; no baseline written" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$today_file")"
  printf '%s\n' "$facts" > "$today_file"
  echo "baseline written: $today_file"
  exit 0
fi

echo "$facts"
echo
if [[ -z "$baseline_file" ]]; then
  # Dated directory names sort chronologically.
  baseline_file="$(ls -1 archive/*/survey-baseline.txt 2>/dev/null | sort | tail -n1 || true)"
fi
cur="$(mktemp)"; trap 'rm -f "$cur"' EXIT
printf '%s\n' "$facts" > "$cur"
survey_verdict "${baseline_file:-/nonexistent}" "$cur"
