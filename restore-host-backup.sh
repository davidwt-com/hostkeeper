#!/usr/bin/env bash
# Upload one fetched host-backup archive and the restore runner to the host,
# verify both, and run the restore in one interactive session.
#
#   ./restore-host-backup.sh <archive/YYYY-MM-DD/YYYYMMDD-HHMMSS.tar.gz> [phase ...]
#
# Phases, always run in this order (name some to run only those):
#
#   apt accounts sbin etc home root cron projects services
#
# HUMAN-RUN ONLY. The runner writes /etc, accounts, /root and the rest as
# root, so it runs under a real `sudo`, which asks for your password — that
# prompt is the control, exactly as for fetch-host-backup.sh, and no wrapper
# action can do any of this. The archive carries root-only secrets (password
# hashes, SSH host keys, application keys), and the runner's phases prompt
# for "yes" in your terminal. An agent session must never run this script.
#
# Steps:
#   1. Validate the archive path and the phase names, and refuse unless stdin
#      is a terminal, before any connection (and before .env is read via
#      ssh-lib.sh).
#   2. Upload the archive and remote/restore-runner.sh to your remote home as
#      .part files (mode 0600), check both sha256 sums against the local
#      copies, then rename them.
#   3. One tty session: sudo bash ~/restore-runner.sh --client-addr <addr>
#      ~/<archive> [phase ...] — one password prompt; each phase previews,
#      then asks for "yes". <addr> is this session's client address, expanded
#      by the remote shell (see run_line). The runner moves the archive into
#      BACKUP_ROOT/host/ when it stages it. When services restarts ssh or ufw,
#      it waits for "ok" once a new, non-multiplexed login works.
#   4. On exit, remove whatever upload is still in your remote home (as you,
#      no sudo) and warn, with the rm line, if anything could not be removed.
#
# Re-running with the same archive is fine: the uploads are replaced.

set -euo pipefail

PHASES=(apt accounts sbin etc home root cron projects services)
RUNNER=restore-runner.sh

usage() {
  echo "usage: $0 <path/to/YYYYMMDD-HHMMSS.tar.gz> [phase ...]" >&2
  echo "phases: ${PHASES[*]}" >&2
  exit 1
}

valid_name() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}\.tar\.gz$ ]]; }

[[ $# -ge 1 ]] || usage
case "$1" in -h|--help) usage ;; esac

# Validate before any connection is opened: the name ends up inside remote
# commands, so nothing but the exact archive shape gets that far. The path is
# resolved against the caller's directory, before the cd below.
arc="$(basename -- "$1")"
valid_name "$arc" || { echo "refused: bad archive name '$arc' (expected YYYYMMDD-HHMMSS.tar.gz)" >&2; exit 1; }
[[ -f "$1" ]] || { echo "refused: no such file: $1" >&2; exit 1; }
arc_path="$(cd "$(dirname -- "$1")" && pwd -P)/${arc}"
shift

# Phase names travel on the run line too: only known names, each once, put
# back into table order (the runner does the same, and refuses duplicates).
# (A plain " a b " string, not an associative array: the local side may be
# macOS's bash 3.2.)
named=" "
for p in "$@"; do
  known=0
  for q in "${PHASES[@]}"; do [[ "$p" == "$q" ]] && known=1; done
  [[ $known -eq 1 ]] || { echo "refused: unknown phase '$p' (phases: ${PHASES[*]})" >&2; exit 1; }
  [[ "$named" != *" $p "* ]] || { echo "refused: phase '$p' named twice" >&2; exit 1; }
  named+="$p "
done
run_phases=()
for q in "${PHASES[@]}"; do
  if [[ "$named" == *" $q "* ]]; then run_phases+=("$q"); fi
done

# Interactive only: the runner asks for the sudo password and a "yes" per
# phase in this terminal. Checked before .env is read or anything is uploaded,
# so a non-interactive caller (a pipe, a cron job, an agent session) is
# stopped before the archive's secrets leave this machine.
[[ -t 0 ]] || { echo "refused: run this from an interactive terminal (stdin is not a tty)" >&2; exit 1; }

cd "$(dirname "$0")"
[[ -f "remote/${RUNNER}" ]] || { echo "error: remote/${RUNNER} not found in this checkout" >&2; exit 1; }

# The wrapper is not needed (on a blank host it is not there yet), so unlike
# fetch-host-backup.sh this does not require REMOTE_MAINT_PATH.
# shellcheck source=ssh-lib.sh
source ./ssh-lib.sh

# The runner checks the restored sshd configuration for a login from the
# address this session comes from before it restarts ssh. sudo drops
# SSH_CONNECTION, so the REMOTE shell expands it here, before sudo runs: the
# single quotes keep it literal on this side.
run_line="sudo bash ~/${RUNNER} --client-addr "'"${SSH_CONNECTION%% *}"'" ~/${arc}"
[[ ${#run_phases[@]} -eq 0 ]] || run_line+=" ${run_phases[*]}"

# From the first upload on, the remote home may hold a root-secret copy. On
# every exit, remove what is left there (the runner moves the archive out when
# it stages it; the runner itself and any .part stay behind) and check, in the
# same ssh call, that it is gone. If that cannot be confirmed, say so loudly.
uploaded=0
on_exit() {
  [[ $uploaded -eq 1 ]] || return 0
  local all=("$arc" "${arc}.part" "$RUNNER" "${RUNNER}.part")
  local names="${all[*]}"
  local out left=() n k
  out="$(hostkeeper_ssh "cd ~ && rm -f -- ${names}; ls -d -- ${names} 2>/dev/null; echo hostkeeper-check-done" 2>/dev/null)" || true
  if [[ "$out" == *hostkeeper-check-done* ]]; then
    # Keep only lines that are one of the four names: anything else the remote
    # side printed (a login banner, a shell rc echo) is not a leftover.
    while read -r n; do
      for k in "${all[@]}"; do
        if [[ "$n" == "$k" ]]; then left+=("$n"); fi
      done
    done <<<"$out"
    if [[ ${#left[@]} -eq 0 ]]; then
      echo "uploads removed from your remote home."
      return 0
    fi
    echo >&2
    echo "WARNING: these uploads are still in your remote home:" >&2
  else
    # Could not reach the host to check. Name all four: a drop between the
    # two renames, or a copy left by an earlier dropped run, can leave any of
    # them (and rm -f on a name that is not there is harmless).
    left=("${all[@]}")
    echo >&2
    echo "WARNING: could not reach the host to remove the uploads; these may" >&2
    echo "still be in your remote home:" >&2
  fi
  for n in "${left[@]}"; do echo "  ~/${n}" >&2; done
  echo "The archive holds root-only secrets. Re-run this script to retry, or" >&2
  echo "remove them on the host with:" >&2
  echo "  rm -f $(printf '~/%s ' "${left[@]}" | sed 's/ $//')" >&2
}
trap on_exit EXIT

local_arc_sum="$(sha256sum "$arc_path" | awk '{print $1}')"
local_runner_sum="$(sha256sum "remote/${RUNNER}" | awk '{print $1}')"

# Upload under .part names, created empty with mode 0600 first so the copy is
# never readable by anyone else, and only rename once both checksums match:
# nothing at the final names is ever an unverified copy. The renames use -T so
# a directory (or a link to one) at a final name is refused, not moved into.
echo "uploading ${arc} and ${RUNNER} to your remote home..."
hostkeeper_ssh "umask 077 && cd ~ && rm -f -- ${arc}.part ${RUNNER}.part && : > ${arc}.part && : > ${RUNNER}.part"
# Armed only now: until the first byte is sent there is nothing secret to
# leave behind, and a host that is unreachable from the start (say, before
# HostName points at a new box) must not raise a false alarm.
uploaded=1
scp -q "${HOSTKEEPER_SSH_OPTS[@]}" "$arc_path" "${SSH_ALIAS}:${arc}.part"
scp -q "${HOSTKEEPER_SSH_OPTS[@]}" "remote/${RUNNER}" "${SSH_ALIAS}:${RUNNER}.part"

sums="$(hostkeeper_ssh "cd ~ && chmod 600 -- ${arc}.part ${RUNNER}.part && sha256sum -- ${arc}.part ${RUNNER}.part")" || sums=""
remote_arc_sum="$(awk -v f="${arc}.part" '$2 == f {print $1}' <<<"$sums")"
remote_runner_sum="$(awk -v f="${RUNNER}.part" '$2 == f {print $1}' <<<"$sums")"

if [[ -z "$remote_arc_sum" || "$remote_arc_sum" != "$local_arc_sum" \
   || -z "$remote_runner_sum" || "$remote_runner_sum" != "$local_runner_sum" ]]; then
  echo "CHECKSUM MISMATCH — not starting the restore" >&2
  echo "  ${arc}: local ${local_arc_sum}, remote ${remote_arc_sum:-<none>}" >&2
  echo "  ${RUNNER}: local ${local_runner_sum}, remote ${remote_runner_sum:-<none>}" >&2
  exit 1
fi

hostkeeper_ssh "cd ~ && mv -fT -- ${arc}.part ${arc} && mv -fT -- ${RUNNER}.part ${RUNNER}"
echo "verified: ${arc} (sha256 ${local_arc_sum})"

# When services restarts ssh or ufw, the runner holds this session open until
# a NEW login works. One that rides this script's shared connection
# (ControlMaster; connect.sh and check.sh do) proves nothing, so name one that
# opens its own. (ssh-lib.sh already prints the alias.)
echo "when the services phase restarts ssh or ufw, the runner waits until you have opened"
echo "a NEW login from another terminal, with its own connection:"
echo "  ssh -o ControlMaster=no -o ControlPath=none ${SSH_ALIAS}"
echo "keep this session open until then."

# One tty session for the whole run: one sudo password prompt, and every
# phase's yes/N prompt answered in this terminal.
echo "starting the restore runner (sudo will ask for your password)..."
rc=0
hostkeeper_ssh_tty "$run_line" || rc=$?

case "$rc" in
  0)   echo "restore session finished (see the runner's summary above)." ;;
  1)   echo "the runner refused before writing (nothing written by the phase that refused;" >&2
       echo "phases before it keep their changes), or sudo failed — see above." >&2 ;;
  2)   echo "a phase failed after writing and was rolled back as far as it can be; the run" >&2
       echo "stopped there. See the runner's lines above for what stays (packages, started" >&2
       echo "services, accounts it could not undo)." >&2 ;;
  255) echo "the ssh connection failed or dropped during the session." >&2 ;;
  129|130|143) echo "the restore run was interrupted (exit ${rc})." >&2 ;;
  *)   echo "the runner stopped with exit ${rc} (refused, sudo failed, or an error) — see above." >&2 ;;
esac
echo "next: re-run ./restore-survey.sh to see where the host stands."
exit "$rc"
