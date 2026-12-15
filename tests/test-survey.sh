#!/usr/bin/env bash
# Offline tests for restore-survey.sh --compare (the verdict logic only; the
# collection path needs a real host and is never run here).

set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib.sh
source tests/lib.sh

cat > "$T_TMP/base.txt" <<'BASE'
reachable: yes
os_id: debian
os_pretty: Debian GNU/Linux 13 (trixie)
codename: trixie
kernel: 6.12.0-1-amd64
hostname: examplehost
ipv4: addr-a
ipv6: none
uptime: up 3 days
machine_id_mtime: 1700000000
wrapper_present: yes
wrapper_grant: yes
tool_docker: yes
tool_compose: yes
tool_ufw: yes
tool_fail2ban: yes
tool_rsync: yes
pkg_count: 500
accounts: alice:1000,bob:1001
containers: app,db
BASE

# run <label> [sed-expr...]: derive cur.txt from base.txt, run --compare.
run() {
  local sedargs=() e
  for e in "$@"; do sedargs+=(-e "$e"); done
  if [[ ${#sedargs[@]} -gt 0 ]]; then sed "${sedargs[@]}" "$T_TMP/base.txt" > "$T_TMP/cur.txt"
  else cp "$T_TMP/base.txt" "$T_TMP/cur.txt"; fi
  bash restore-survey.sh --compare "$T_TMP/base.txt" "$T_TMP/cur.txt" > "$T_TMP/out.txt" 2>&1
}

run
t_grep '^verdict: SAME-DISK$' "$T_TMP/out.txt" "same"

run 's/^reachable: yes/reachable: no/'
t_grep '^verdict: UNREACHABLE$' "$T_TMP/out.txt" "unreachable verdict"
t_grep 'prerequisite' "$T_TMP/out.txt" "unreachable shows prerequisites"

bash restore-survey.sh --compare "$T_TMP/missing.txt" "$T_TMP/base.txt" > "$T_TMP/out.txt" 2>&1
t_grep '^verdict: UNKNOWN$' "$T_TMP/out.txt" "no baseline"

run 's/^os_id: debian/os_id: ubuntu/'
t_grep '^verdict: OTHER-DISTRIBUTION$' "$T_TMP/out.txt" "other distro"

run 's/^codename: trixie/codename: forky/'
t_grep '^verdict: CROSS-RELEASE$' "$T_TMP/out.txt" "cross-release verdict"
t_grep 'cross-release mode' "$T_TMP/out.txt" "cross-release mentions mode"

run 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    's/^wrapper_present: yes/wrapper_present: no/' 's/^pkg_count: 500/pkg_count: 290/'
t_grep '^verdict: FRESH$' "$T_TMP/out.txt" "fresh"

run 's/^wrapper_present: yes/wrapper_present: no/'
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "partial verdict"
t_grep '^differs: wrapper_present$' "$T_TMP/out.txt" "partial names differing key"

run 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    's/^wrapper_present: yes/wrapper_present: no/' 's/^pkg_count: 500/pkg_count: 300/'
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "fresh threshold (exactly 60%) is PARTIAL"

run 's/^ipv4: .*/ipv4: changed/' 's/^uptime: .*/uptime: up 1 minute/'
t_grep '^verdict: SAME-DISK$' "$T_TMP/out.txt" "volatile-only differences stay SAME-DISK"
t_nogrep '^differs: ' "$T_TMP/out.txt" "volatile keys are not listed as differs"

# Remote collection body, run locally: tool probes must find binaries that
# live only in an sbin dir (not in the ssh user's PATH).
sed -n "/<<'REMOTE'/,/^REMOTE\$/p" restore-survey.sh | sed '1d;$d' > "$T_TMP/body.sh"
mkdir -p "$T_TMP/sbin"
printf '#!/bin/sh\nexit 0\n' > "$T_TMP/sbin/ufw"; chmod +x "$T_TMP/sbin/ufw"
if command -v ufw >/dev/null 2>&1; then
  echo "skip: ufw already on PATH"
else
  RM=/nonexistent HK_EXTRA_PATH="$T_TMP/sbin" bash "$T_TMP/body.sh" > "$T_TMP/facts.txt" 2>/dev/null
  t_grep '^tool_ufw: yes$' "$T_TMP/facts.txt" "ufw in an sbin dir is detected"
  RM=/nonexistent HK_EXTRA_PATH=/nonexistent bash "$T_TMP/body.sh" > "$T_TMP/facts.txt" 2>/dev/null
  t_grep '^tool_ufw: no$' "$T_TMP/facts.txt" "ufw absent everywhere reports no"
fi

t_done
