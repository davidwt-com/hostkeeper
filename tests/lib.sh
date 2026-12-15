#!/usr/bin/env bash
# Tiny assertion harness shared by tests/test-*.sh. Source it, call the t_*
# helpers, and finish with t_done. No test framework dependency on purpose:
# the repo is plain bash and the tests should read the same way.

T_PASS=0
T_FAIL=0
T_TMP="$(mktemp -d)"
trap 'rm -rf "$T_TMP"' EXIT

_t_ok()   { T_PASS=$((T_PASS + 1)); }
_t_fail() { T_FAIL=$((T_FAIL + 1)); echo "FAIL: $1" >&2; shift; for l in "$@"; do echo "      $l" >&2; done; }

# t_eq <got> <want> <label>
t_eq() {
  if [[ "$1" == "$2" ]]; then _t_ok; else _t_fail "$3" "got:  $1" "want: $2"; fi
}

# t_grep <pattern> <file> <label>  (extended regex; passes if it matches)
t_grep() {
  if grep -q -E -e "$1" "$2" 2>/dev/null; then _t_ok; else _t_fail "$3" "pattern not found: $1" "in: $2"; fi
}

# t_nogrep <pattern> <file> <label>  (passes if it does NOT match)
t_nogrep() {
  if grep -q -E -e "$1" "$2" 2>/dev/null; then _t_fail "$3" "unexpected match: $1" "in: $2"; else _t_ok; fi
}

# t_file <path> <label>
t_file() {
  if [[ -e "$1" ]]; then _t_ok; else _t_fail "$2" "missing: $1"; fi
}

# t_nofile <path> <label>
t_nofile() {
  if [[ ! -e "$1" ]]; then _t_ok; else _t_fail "$2" "unexpected: $1"; fi
}

# t_done: summary line; non-zero exit if anything failed.
t_done() {
  echo "${T_PASS} passed, ${T_FAIL} failed"
  [[ $T_FAIL -eq 0 ]] || exit 1
}
