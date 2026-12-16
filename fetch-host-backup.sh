#!/usr/bin/env bash
# Copy one host-backup archive from the host to this checkout's archive/
# directory (gitignored), verify it, and remove the staged copy.
#
#   ./fetch-host-backup.sh [YYYYMMDD-HHMMSS.tar.gz]   (no argument = newest)
#
# HUMAN-RUN ONLY. The archives live root-only (0700 dir, 0600 files) and no
# wrapper action reads them back out, by design: they hold root-only secrets
# (password hashes, SSH host keys, application keys). Staging a copy you can
# download therefore takes a real `sudo`, which asks for your password —
# that prompt is the control, so an agent session must never run this.
#
# The retrieved archive carries those same secrets. Keep it out of git
# (archive/ is gitignored) and off shared or synced drives.

set -euo pipefail
cd "$(dirname "$0")"

usage() { echo "usage: $0 [YYYYMMDD-HHMMSS.tar.gz]" >&2; exit 1; }

# Must match BACKUP_ROOT in remote/claude-maint, plus the host/ subdirectory.
REMOTE_HOST_BACKUPS=/var/backups/hostkeeper/host

valid_name() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}\.tar\.gz$ ]]; }

dest_for() { echo "archive/${1:0:4}-${1:4:2}-${1:6:2}"; }

# Refuse to overwrite a copy that is already here.
check_dest() {
  local d; d="$(dest_for "$1")"
  if [[ -e "${d}/$1" ]]; then
    echo "refused: ${d}/$1 already exists — move it aside first" >&2
    exit 1
  fi
}

[[ $# -le 1 ]] || usage
arc="${1:-}"

# Validate before any connection is opened: the name ends up inside remote
# commands, so nothing but the exact archive shape gets that far.
if [[ -n "$arc" ]]; then
  valid_name "$arc" || { echo "refused: bad archive name '$arc' (expected YYYYMMDD-HHMMSS.tar.gz)" >&2; exit 1; }
  check_dest "$arc"
fi

# shellcheck source=ssh-lib.sh
source ./ssh-lib.sh
: "${REMOTE_MAINT_PATH:?REMOTE_MAINT_PATH is empty in .env — run ./install-local.sh}"

if [[ -z "$arc" ]]; then
  listing="$(hostkeeper_ssh "sudo '$REMOTE_MAINT_PATH' host-backup-ls")"
  if [[ "$listing" == "no host backups"* ]]; then
    echo "$listing — run host-backup first: sudo $REMOTE_MAINT_PATH host-backup" >&2
    exit 1
  fi
  arc="$(awk 'NR==2 {print $1}' <<<"$listing")"
  valid_name "$arc" || { echo "error: could not read the newest archive from host-backup-ls" >&2; exit 1; }
  echo "newest host backup: $arc"
  check_dest "$arc"
fi

dest="$(dest_for "$arc")"

# If anything below fails after staging, say so: a root-secret copy is left
# in the remote home, and the operator must know to remove it.
staged=0 done=0
on_exit() {
  if [[ $staged -eq 1 && $done -eq 0 ]]; then
    echo >&2
    echo "INCOMPLETE: the staged copy is still in your remote home and holds" >&2
    echo "root-only secrets. Retry, or remove it on the host with:" >&2
    echo "  rm -f ~/${arc}" >&2
    if [[ -e "${dest}/${arc}.part" ]]; then
      echo "Unverified local download kept at ${dest}/${arc}.part" >&2
    fi
  fi
}
trap on_exit EXIT

echo "staging $arc in your remote home (sudo will ask for your password)..."
hostkeeper_ssh_tty "sudo install -m 600 -o \"\$(id -un)\" -g \"\$(id -gn)\" '${REMOTE_HOST_BACKUPS}/${arc}' \"\$HOME/${arc}\""
staged=1

# Download under a .part name and only rename it once the checksums match,
# so nothing at the final name is ever an unverified copy.
mkdir -p "$dest"
echo "downloading to ${dest}/ ..."
scp -q "${HOSTKEEPER_SSH_OPTS[@]}" "${SSH_ALIAS}:${arc}" "${dest}/${arc}.part"
chmod 600 "${dest}/${arc}.part"

remote_sum="$(hostkeeper_ssh "sha256sum \"\$HOME/${arc}\"" | awk '{print $1}')" || remote_sum=""
local_sum="$(sha256sum "${dest}/${arc}.part" | awk '{print $1}')"

if [[ -z "$remote_sum" || "$remote_sum" != "$local_sum" ]]; then
  echo "CHECKSUM MISMATCH — keeping both copies for inspection" >&2
  echo "  remote ~/${arc}: ${remote_sum:-<none>}" >&2
  echo "  local  ${dest}/${arc}.part: ${local_sum}" >&2
  exit 1
fi

mv "${dest}/${arc}.part" "${dest}/${arc}"
hostkeeper_ssh "rm -f \"\$HOME/${arc}\""
done=1
echo "ok: ${dest}/${arc}"
echo "sha256: ${local_sum}"
echo "staged copy removed from the host."
echo "tip: capture a restore baseline too: ./restore-survey.sh --baseline"
