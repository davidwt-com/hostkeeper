#!/usr/bin/env bash
# Offline tests for restore-survey.sh --compare (the verdict logic only; the
# collection path needs a real host and is never run here).
#
# The script is never run from the checkout: its live mode sources
# ssh-lib.sh, which reads the real .env and connects to the real host. Every
# case runs a copy in $SV, next to a stub ssh-lib.sh and no .env. The stub
# prints STUB WENT LIVE and exits 97 as soon as it is sourced, so a case that
# would have gone live ends there, visibly, and touches nothing.

set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib.sh
source tests/lib.sh

SV="$T_TMP/sv"
mkdir -p "$SV"
cp restore-survey.sh "$SV/restore-survey.sh"
cat > "$SV/ssh-lib.sh" <<'STUB'
# Test stub: sourcing it means the survey was about to go live.
echo "STUB WENT LIVE"
echo "STUB WENT LIVE" >&2
hostkeeper_ssh() { echo "STUB WENT LIVE"; exit 97; }
hostkeeper_ssh_tty() { echo "STUB WENT LIVE"; exit 97; }
exit 97
STUB
SURVEY="$SV/restore-survey.sh"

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
  RC=0
  bash "$SURVEY" --compare "$T_TMP/base.txt" "$T_TMP/cur.txt" > "$T_TMP/out.txt" 2>&1 || RC=$?
  offline_ok "${CASE:-compare}"
}

# offline_ok <label>: the last run stayed offline: the stub never sourced.
offline_ok() {
  t_nogrep 'STUB WENT LIVE' "$T_TMP/out.txt" "$1: never went live"
  if [[ $RC -eq 97 ]]; then _t_fail "$1: exit 97 (the stub's)"; else _t_ok; fi
}

run
t_grep '^verdict: SAME-DISK$' "$T_TMP/out.txt" "same"

run 's/^reachable: yes/reachable: no/'
t_grep '^verdict: UNREACHABLE$' "$T_TMP/out.txt" "unreachable verdict"
t_grep 'prerequisite' "$T_TMP/out.txt" "unreachable shows prerequisites"

RC=0
bash "$SURVEY" --compare "$T_TMP/missing.txt" "$T_TMP/base.txt" > "$T_TMP/out.txt" 2>&1 || RC=$?
offline_ok "no baseline"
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

# --- facts are data, never code ------------------------------------------------
#
# Fact values come from the host (or a baseline saved from it). An array
# subscript inside bash arithmetic runs command substitutions, so a value
# used as a number must be checked to be one first; anything else differs.

PWN="$T_TMP/pwned"
INJ='BASH_VERSINFO[$(touch '"$PWN"')0]'
CASE="injected mtime" run "s|^machine_id_mtime: .*|machine_id_mtime: $INJ|" \
    's/^wrapper_present: yes/wrapper_present: no/' 's/^pkg_count: 500/pkg_count: 290/'
t_nofile "$PWN" "injected mtime (cur): the command substitution never ran"
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "injected mtime (cur): PARTIAL"
CASE="injected count" run 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    's/^wrapper_present: yes/wrapper_present: no/' "s|^pkg_count: .*|pkg_count: $INJ|"
t_nofile "$PWN" "injected pkg_count (cur): the command substitution never ran"
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "injected pkg_count (cur): PARTIAL"
# The same in the baseline.
sed -e "s|^machine_id_mtime: .*|machine_id_mtime: $INJ|" -e "s|^pkg_count: .*|pkg_count: $INJ|" \
  "$T_TMP/base.txt" > "$T_TMP/base-inj.txt"
sed -e 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    -e 's/^wrapper_present: yes/wrapper_present: no/' -e 's/^pkg_count: 500/pkg_count: 290/' \
  "$T_TMP/base.txt" > "$T_TMP/cur.txt"
RC=0
bash "$SURVEY" --compare "$T_TMP/base-inj.txt" "$T_TMP/cur.txt" > "$T_TMP/out.txt" 2>&1 || RC=$?
offline_ok "injected baseline"
t_nofile "$PWN" "injected baseline: the command substitution never ran"
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "injected baseline: PARTIAL"

# An empty count (a truncated or hand-edited baseline) is not a syntax error
# that skips the offline exit and goes live: a verdict, exit 0, offline.
CASE="empty count" run 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    's/^wrapper_present: yes/wrapper_present: no/' 's/^pkg_count: 500/pkg_count: /'
t_eq "$RC" "0" "empty pkg_count: exit 0, as other compares"
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "empty pkg_count: PARTIAL"
t_nogrep 'syntax error|operand expected' "$T_TMP/out.txt" "empty pkg_count: no arithmetic error"
# A leading zero is decimal, not an octal error.
CASE="leading zero" run 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    's/^wrapper_present: yes/wrapper_present: no/' 's/^pkg_count: 500/pkg_count: 0290/'
t_grep '^verdict: FRESH$' "$T_TMP/out.txt" "pkg_count 0290: read as 290 (FRESH)"
t_nogrep 'value too great' "$T_TMP/out.txt" "pkg_count 0290: no octal error"
# A count too long to compute with (ten times it would wrap past 2^63) is
# not a number here: PARTIAL, not a FRESH from a wrapped product.
CASE="huge count" run 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    's/^wrapper_present: yes/wrapper_present: no/' 's/^pkg_count: 500/pkg_count: 999999999999999999/'
t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "pkg_count of 18 digits: PARTIAL"

# --- live mode, against a stub host: no terminal escapes get through -----------
#
# A second copy whose stub ssh-lib.sh answers with canned facts (a hostile
# host's), so the printing path runs without any host.
SVL="$T_TMP/svl"
mkdir -p "$SVL"
cp restore-survey.sh "$SVL/restore-survey.sh"
cat > "$SVL/ssh-lib.sh" <<'STUB'
# Test stub: a "host" that answers with the facts file in STUB_FACTS.
REMOTE_MAINT_PATH=/nonexistent/claude-maint
hostkeeper_ssh() { cat "$STUB_FACTS"; }
hostkeeper_ssh_tty() { echo "STUB WENT LIVE"; exit 97; }
STUB
ESC=$'\e' BEL=$'\a'
sed "s|^os_pretty: .*|os_pretty: Evil${ESC}]0;title${BEL}${ESC}[31mRED|" "$T_TMP/base.txt" > "$T_TMP/hostile.txt"
STUB_FACTS="$T_TMP/hostile.txt" bash "$SVL/restore-survey.sh" > "$T_TMP/out.txt" 2>&1
t_grep '^os_pretty: Evil\]0;title\[31mRED$' "$T_TMP/out.txt" "live, escapes: the fact is printed with its control characters stripped"
t_nogrep "$ESC" "$T_TMP/out.txt" "live, escapes: no ESC byte printed"
t_nogrep "$BEL" "$T_TMP/out.txt" "live, escapes: no BEL byte printed"
t_grep '^verdict: UNKNOWN$' "$T_TMP/out.txt" "live, escapes: a verdict follows"
STUB_FACTS="$T_TMP/hostile.txt" bash "$SVL/restore-survey.sh" --baseline > "$T_TMP/out.txt" 2>&1
t_grep '^baseline written: ' "$T_TMP/out.txt" "live, escapes: baseline written"
bl="$(ls "$SVL"/archive/*/survey-baseline.txt 2>/dev/null | head -1)"
t_grep '^os_pretty: Evil' "${bl:-/nonexistent}" "live, escapes: the baseline holds the fact"
t_nogrep "$ESC" "${bl:-/nonexistent}" "live, escapes: the baseline holds no ESC byte"

# --- digits are ASCII digits, whatever the locale ---------------------------------
#
# Under a UTF-8 locale [0-9] can also match other scripts' digits, which
# bash arithmetic then rejects with an error (under set -e, the end of the
# script, with no verdict). A value holding one (U+0663 here) differs.
U0663=$'\xd9\xa3'
sed -e "s/^pkg_count: .*/pkg_count: 5${U0663}0/" "$T_TMP/base.txt" > "$T_TMP/base-u.txt"
sed -e 's/^machine_id_mtime: 1700000000/machine_id_mtime: 1700001000/' \
    -e 's/^wrapper_present: yes/wrapper_present: no/' -e 's/^pkg_count: 500/pkg_count: 290/' \
  "$T_TMP/base.txt" > "$T_TMP/cur-u.txt"
for loc in C.UTF-8 en_US.UTF-8; do
  RC=0
  LC_ALL=$loc bash "$SURVEY" --compare "$T_TMP/base-u.txt" "$T_TMP/cur-u.txt" > "$T_TMP/out.txt" 2>&1 || RC=$?
  offline_ok "non-ASCII digit, $loc, compare"
  t_eq "$RC" "0" "non-ASCII digit, $loc, compare: exit 0"
  t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "non-ASCII digit, $loc, compare: PARTIAL"
  t_nogrep 'invalid|syntax error|integer' "$T_TMP/out.txt" "non-ASCII digit, $loc, compare: no arithmetic error"
  # Live mode (the canned-facts stub), the baseline holding the digit.
  RC=0
  LC_ALL=$loc STUB_FACTS="$T_TMP/cur-u.txt" bash "$SVL/restore-survey.sh" --against "$T_TMP/base-u.txt" \
    > "$T_TMP/out.txt" 2>&1 || RC=$?
  t_eq "$RC" "0" "non-ASCII digit, $loc, live: exit 0"
  t_grep '^verdict: PARTIAL$' "$T_TMP/out.txt" "non-ASCII digit, $loc, live: a verdict (PARTIAL)"
  t_nogrep 'invalid|syntax error|integer' "$T_TMP/out.txt" "non-ASCII digit, $loc, live: no arithmetic error"
done

# --- one mode only ------------------------------------------------------------------
#
# The last mode flag used to win, so --compare followed by --baseline went
# live. Two mode flags, in any order, are bad usage, refused before anything
# is sourced (the stub's marker never appears).
printf 'reachable: yes\n' > "$T_TMP/f.txt"
F="$T_TMP/f.txt"
for args in "--compare $F $F --baseline" "--baseline --compare $F $F" \
            "--compare $F $F --against $F" "--against $F --compare $F $F" \
            "--baseline --against $F" "--against $F --baseline" \
            "--compare $F $F --compare $F $F"; do
  RC=0
  # shellcheck disable=SC2086  # the words are the arguments
  bash "$SURVEY" $args > "$T_TMP/out.txt" 2>&1 || RC=$?
  offline_ok "modes '${args//$T_TMP\//}'"
  t_eq "$RC" "1" "modes '${args//$T_TMP\//}': exit 1 (bad usage)"
  t_grep '^usage: ' "$T_TMP/out.txt" "modes '${args//$T_TMP\//}': prints the usage"
done

# Remote collection body, run locally: tool probes must find binaries that
# live only in an sbin dir (not in the ssh user's PATH).
sed -n "/<<'REMOTE'/,/^REMOTE\$/p" "$SURVEY" | sed '1d;$d' > "$T_TMP/body.sh"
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
