#!/usr/bin/env bash
# Run every tests/test-*.sh; exit 0 only if all of them pass.

set -uo pipefail
cd "$(dirname "$0")/.."

shopt -s nullglob
rc=0
for t in tests/test-*.sh; do
  echo "== $t"
  bash "$t" || rc=1
done
if [[ $rc -eq 0 ]]; then echo "ALL TESTS PASSED"; else echo "SOME TESTS FAILED" >&2; fi
exit $rc
