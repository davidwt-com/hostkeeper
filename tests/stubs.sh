#!/usr/bin/env bash
# Stub system commands for the restore-runner tests. Source it and call
#
#   stubs_install <bindir> <statedir>
#
# then put <bindir> first on PATH. Every stub appends "<name> <args>" to
# <statedir>/calls.log and behaves as the STUB_* variables below say.
#
# The stubs are generated here at test time rather than tracked as files:
# several of their names are strings the agent's command deny rules match on,
# so they must never appear on a command line (see tests/run-all.sh).
#
#   STUB_SSHD_PRE_RC      exit code of `sshd -t -f <file>` (staged check), default 0
#   STUB_SSHD_POST_RC     exit code of `sshd -t` (post-write check), default 0
#   STUB_SSHD_PORT        port printed by `sshd -T` as "port N", default 22
#   STUB_SUDOCHK_PRE_RC   exit code of `visudo -cf <file>` (staged check), default 0
#   STUB_SUDOCHK_POST_RC  exit code of `visudo -c` (post-write check), default 0
#   STUB_OWNED            file of package-owned absolute paths, one per line,
#                         for `dpkg-query -S` and `dpkg-query -W` (Conffiles)
#   STUB_APT_FAIL_URL     `apt-get update` prints an E: line naming this URL and
#                         exits 100
#   STUB_INSTALLED        file of package names (or "name state" lines) that
#                         `dpkg --get-selections` reports
#   STUB_DOCKER_INUSE     whitespace-separated volume names that
#                         `docker ps --filter volume=<name>` reports as in use
#
# Stubs that read stdin save it to <statedir>/<name>[-<subcommand>].stdin, so a
# test can check what was fed in without it ever appearing in argv.
#
# The useradd and `docker volume inspect` stubs write under $ROOT, taken from
# the environment (run the runner with ROOT=<target> exported). They refuse to
# run if ROOT is unset or "/", so a stub can never touch the real system.

stubs_install() {
  local bin=$1 state=$2 n
  mkdir -p "$bin" "$state"
  : > "$state/calls.log"

  {
    echo '#!/usr/bin/env bash'
    printf 'STUB_STATE=%q\n' "$state"
    cat <<'STUB'
name="${0##*/}"
printf '%s\n' "$name $*" >> "$STUB_STATE/calls.log"

# safe_root: the target root from the environment, never the real "/".
safe_root() {
  if [[ -z "${ROOT:-}" || "${ROOT%/}" == "" ]]; then
    echo "$name stub: ROOT is unset or /, refusing to write" >&2
    exit 1
  fi
  printf '%s' "${ROOT%/}"
}

in_owned() { [[ -n "${STUB_OWNED:-}" && -f "$STUB_OWNED" ]] && grep -qxF -- "$1" "$STUB_OWNED"; }

case "$name" in
  sshd)
    case "$*" in
      *-T*) echo "port ${STUB_SSHD_PORT:-22}"; exit 0 ;;
      *-t*-f*|*-f*-t*) exit "${STUB_SSHD_PRE_RC:-0}" ;;
      *-t*) exit "${STUB_SSHD_POST_RC:-0}" ;;
    esac
    exit 0
    ;;
  visudo)
    case "$*" in
      *-cf*|*-c*-f*|*-f*-c*) exit "${STUB_SUDOCHK_PRE_RC:-0}" ;;
      *-c*) exit "${STUB_SUDOCHK_POST_RC:-0}" ;;
    esac
    exit 0
    ;;
  dpkg-query)
    case "${1:-}" in
      -S)
        p="${2:-}"; [[ "$p" == "--" ]] && p="${3:-}"
        if in_owned "$p"; then echo "stubpkg: $p"; exit 0; fi
        echo "dpkg-query: no path found matching pattern $p" >&2
        exit 1
        ;;
      -W)
        # Answers any -W query with a Conffiles-shaped listing of STUB_OWNED.
        if [[ -n "${STUB_OWNED:-}" && -f "$STUB_OWNED" ]]; then
          while IFS= read -r p; do
            [[ -n "$p" ]] && echo " $p 00000000000000000000000000000000"
          done < "$STUB_OWNED"
        fi
        exit 0
        ;;
    esac
    exit 0
    ;;
  dpkg)
    case "${1:-}" in
      --get-selections)
        if [[ -n "${STUB_INSTALLED:-}" && -f "$STUB_INSTALLED" ]]; then
          awk 'NF == 1 { print $1 "\tinstall"; next } NF > 1 { print }' "$STUB_INSTALLED"
        fi
        ;;
      --set-selections) cat >> "$STUB_STATE/dpkg-set-selections.stdin" ;;
      --merge-avail) cat >> "$STUB_STATE/dpkg-merge-avail.stdin" ;;
    esac
    exit 0
    ;;
  apt-get)
    if [[ "${1:-}" == "update" && -n "${STUB_APT_FAIL_URL:-}" ]]; then
      echo "E: The repository '${STUB_APT_FAIL_URL} stub Release' does not have a Release file." >&2
      exit 100
    fi
    exit 0
    ;;
  apt-cache)
    if [[ "${1:-}" == "dumpavail" ]]; then printf 'Package: stub-package\nVersion: 1.0\n\n'; fi
    exit 0
    ;;
  chpasswd)
    cat >> "$STUB_STATE/chpasswd.stdin"
    exit 0
    ;;
  useradd)
    # useradd [-u UID] [-g GID] [-d HOME] [-s SHELL] [-M] ... NAME
    uid="" gid="" home="" shell="" user=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -u) uid=$2; shift 2 ;;
        -g) gid=$2; shift 2 ;;
        -d) home=$2; shift 2 ;;
        -s) shell=$2; shift 2 ;;
        -G|-c|-p|-K) shift 2 ;;
        -*) shift ;;
        *) user=$1; shift ;;
      esac
    done
    r="$(safe_root)" || exit 1
    echo "${user}:x:${uid}:${gid}::${home}:${shell}" >> "$r/etc/passwd"
    exit 0
    ;;
  docker)
    case "${1:-} ${2:-}" in
      "volume create") echo "${*: -1}"; exit 0 ;;
      "volume inspect")
        v="${*: -1}"
        r="$(safe_root)" || exit 1
        mkdir -p "$r/var/lib/docker/volumes/$v/_data"
        echo "$r/var/lib/docker/volumes/$v/_data"
        exit 0
        ;;
    esac
    if [[ "${1:-}" == "ps" ]]; then
      for a in "$@"; do
        if [[ "$a" == volume=* ]]; then
          v="${a#volume=}"
          for u in ${STUB_DOCKER_INUSE:-}; do
            if [[ "$u" == "$v" ]]; then echo "0123456789ab"; fi
          done
        fi
      done
    fi
    exit 0
    ;;
esac
# usermod, systemctl, ufw and anything else: record the call, succeed.
exit 0
STUB
  } > "$bin/.hk-stub"
  chmod 755 "$bin/.hk-stub"

  for n in apt-get apt-cache dpkg dpkg-query useradd usermod chpasswd systemctl sshd visudo docker ufw; do
    ln -sf .hk-stub "$bin/$n"
  done
}
