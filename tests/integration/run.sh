#!/usr/bin/env bash
# Opt-in container integration test for remote/restore-runner.sh: runs the
# real runner as real root in throwaway debian:trixie and debian:bookworm
# containers (see in-container.sh for what each case proves). Not part of
# tests/run-all.sh: it needs docker, network for apt, and a few minutes.
#
#   bash tests/integration/run.sh [CASE ...]
#   DOCKER="sg docker -c docker" bash tests/integration/run.sh
#
# Cases: ufw main sudoers-bad sshd-bad apt projects (trixie) and cross
# (bookworm); all of them when none is named. HK_IT_VERBOSE=1 shows every
# runner run's output.
#
# DOCKER is the docker command (default "docker"), split on blanks. The form
# "sg GROUP -c CMD" is for a session that predates its docker-group
# membership: sg -c takes one command string, so this script runs itself
# again under sg with DOCKER=CMD, and from then on calls docker directly.
#
# Safety: every container is --rm, never --privileged, never gets the host's
# docker socket, and uses docker's default bridge network (apt needs it).
# Only tests/ and the runner are mounted, read-only: never the whole repo,
# whose .env and remote/claude-maint must not reach a container. Nothing is
# written outside the containers but docker's local images and build cache
# (hostkeeper-restore-it:<release>; never pushed).

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
IMAGE=hostkeeper-restore-it
ALL_CASES=(trixie:ufw trixie:main trixie:sudoers-bad trixie:sshd-bad trixie:apt trixie:projects bookworm:cross)

read -r -a DK <<< "${DOCKER:-docker}"
if [[ "${DK[0]:-}" == sg && ${#DK[@]} -ge 4 && "${DK[2]}" == -c ]]; then
  if [[ -n "${HK_IT_UNDER_SG:-}" ]]; then
    echo "run.sh: DOCKER still names sg after running under sg" >&2
    exit 1
  fi
  exec sg "${DK[1]}" -c "$(printf '%q ' env HK_IT_UNDER_SG=1 DOCKER="${DK[*]:3}" bash "$HERE/run.sh" "$@")"
fi
[[ ${#DK[@]} -gt 0 ]] || { echo "run.sh: DOCKER is empty" >&2; exit 1; }
dk() { "${DK[@]}" "$@"; }

if ! dk info > /dev/null 2>&1; then
  echo "skipped: docker not reachable"
  exit 0
fi

# The cases to run: named ones (by case name), else all.
cases=()
if [[ $# -eq 0 ]]; then
  cases=("${ALL_CASES[@]}")
else
  for a in "$@"; do
    hit=""
    for c in "${ALL_CASES[@]}"; do
      if [[ "${c#*:}" == "$a" ]]; then hit=$c; fi
    done
    [[ -n "$hit" ]] || { echo "run.sh: unknown case '$a' (cases: ${ALL_CASES[*]#*:})" >&2; exit 1; }
    cases+=("$hit")
  done
fi

# One image per release the chosen cases need. The build context is this
# directory only (no repo files go to the daemon).
declare -A built=()
for c in "${cases[@]}"; do
  rel=${c%%:*}
  [[ -z "${built[$rel]:-}" ]] || continue
  echo "== building $IMAGE:$rel"
  if ! dk build -q --build-arg RELEASE="$rel" -t "$IMAGE:$rel" -f "$HERE/Dockerfile" "$HERE" > /dev/null; then
    echo "run.sh: building $IMAGE:$rel FAILED" >&2
    exit 1
  fi
  built[$rel]=1
done

failed=()
for c in "${cases[@]}"; do
  rel=${c%%:*} name=${c#*:}
  echo "== $rel: $name"
  if ! dk run --rm --pull never \
         -e HK_IT_CONTAINER=1 -e HK_IT_VERBOSE="${HK_IT_VERBOSE:-}" \
         -v "$REPO/tests:/repo/tests:ro" \
         -v "$REPO/remote/restore-runner.sh:/repo/remote/restore-runner.sh:ro" \
         "$IMAGE:$rel" bash /repo/tests/integration/in-container.sh "$name"; then
    failed+=("$c")
  fi
done

echo
if [[ ${#failed[@]} -eq 0 ]]; then
  echo "INTEGRATION PASSED (${#cases[@]} case(s))"
  exit 0
fi
echo "INTEGRATION FAILED: ${failed[*]}" >&2
exit 1
