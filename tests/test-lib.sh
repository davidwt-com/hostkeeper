#!/usr/bin/env bash
# Tests for the assertion harness itself (tests/lib.sh). Each helper is run in
# a subshell with its own counters, and its pass/fail count is checked.

set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib.sh
source tests/lib.sh

# counts <helper> <args...>: "<passed> <failed>" for one call, run apart.
counts() {
  (
    T_PASS=0 T_FAIL=0
    "$@" 2> /dev/null
    echo "$T_PASS $T_FAIL"
  )
}

printf 'abc\n' > "$T_TMP/f.txt"
t_eq "$(counts t_nogrep zzz "$T_TMP/f.txt" x)" "1 0" "t_nogrep: no match passes"
t_eq "$(counts t_nogrep abc "$T_TMP/f.txt" x)" "0 1" "t_nogrep: a match fails"
t_eq "$(counts t_nogrep anything "$T_TMP/missing.txt" x)" "0 1" "t_nogrep: a missing file fails"
t_eq "$(counts t_nogrep zzz <(echo abc) x)" "1 0" "t_nogrep: process substitution, no match passes"
t_eq "$(counts t_nogrep abc <(echo abc) x)" "0 1" "t_nogrep: process substitution, a match fails"
t_eq "$(counts t_grep anything "$T_TMP/missing.txt" x)" "0 1" "t_grep: a missing file fails"

t_done
