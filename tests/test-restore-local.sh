#!/usr/bin/env bash
# Offline tests for restore-host-backup.sh, the human-run uploader that starts
# the restore runner.
#
# Fenced off from the real host: the script runs from a COPY in a temp dir
# (with a fake .env written here from .env.sample's key names), and `ssh` and
# `scp` are stubs generated below, first on PATH. The stubs never exec the
# real tools: the fake ssh runs only the script's plain file commands, against
# a fake remote home, and records the `sudo bash` run line instead of running
# it. The test aborts before running anything if `ssh` or `scp` resolves
# outside the stub directory.

set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib.sh
source tests/lib.sh

REPO="$T_TMP/repo"
BIN="$T_TMP/bin"
STATE="$T_TMP/state"
FAKE_HOME="$T_TMP/home"
LOCAL="$T_TMP/local"
mkdir -p "$REPO/remote" "$BIN" "$STATE" "$FAKE_HOME" "$LOCAL"

cp restore-host-backup.sh ssh-lib.sh "$REPO/" 2>/dev/null
cp remote/restore-runner.sh "$REPO/remote/"

# A test fixture, never the real file: one line per key that .env.sample
# names, with a placeholder value.
ENV_KEYS=()
while IFS= read -r k; do ENV_KEYS+=("$k"); done \
  < <(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' .env.sample)
: > "$REPO/.env"
for k in "${ENV_KEYS[@]}"; do
  case "$k" in
    SSH_ALIAS)         v=fakehost ;;
    REMOTE_MAINT_PATH) v=/fake/claude-maint ;;
    TMUX_SESSION)      v=t ;;
    MAIL_USER)         v=u ;;
    *)                 v=placeholder ;;
  esac
  printf '%s=%s\n' "$k" "$v" >> "$REPO/.env"
done
if ! grep -q '^SSH_ALIAS=fakehost$' "$REPO/.env"; then
  echo "ABORT: .env.sample names no SSH_ALIAS; the fake .env would not point at the stub host" >&2
  exit 1
fi

# Nothing from the caller's environment may leak into the run.
unset "${ENV_KEYS[@]}"
export HOSTKEEPER_CONTROL_PATH="$T_TMP/ctl.sock"
export STUB_STATE="$STATE" FAKE_HOME STUB_STRAY="$T_TMP/stray.log"

# --- stubs --------------------------------------------------------------------

# Fake ssh. Every call appends its argv to ssh.log. Behaviour:
#   -O check / -MNf          exit 0 (no master connection is opened)
#   "sudo bash ~/restore-runner.sh ..."  the run line: append it verbatim to
#                            run.log, snapshot the fake home (mode, name and
#                            sha256 of each file) to snapshot.log, then act as
#                            the runner would: exit STUB_RUN_RC (default 0);
#                            with 0 or 2 the archive has been staged, so the
#                            home copy is gone. STUB_RUN_DROP=1 instead drops
#                            the connection: exit 255, and every later call
#                            fails with 255 too.
#   any other sudo           refused (exit 99): never run
#   anything else            run with bash, HOME and cwd = the fake home.
#                            STUB_SSH_NOISE: print that line first (a login
#                            banner). STUB_DROP_AFTER_MV=1: the rename line
#                            runs, then the connection drops (exit 255, and
#                            every later call too).
cat > "$BIN/ssh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_STATE/ssh.log"
[[ -e "$STUB_STATE/dropped" ]] && exit 255
host="" cmd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) shift 2 ;;
    -O|-MNf) exit 0 ;;
    -t|-q|-T) shift ;;
    -*) echo "stub ssh: unexpected option $1" >&2; exit 98 ;;
    *)
      if [[ -z "$host" ]]; then host=$1
      elif [[ -z "$cmd" ]]; then cmd=$1
      else echo "stub ssh: more than one command argument" >&2; exit 98
      fi
      shift ;;
  esac
done
[[ "$host" == "fakehost" ]] || { echo "stub ssh: unexpected host '$host'" >&2; exit 98; }
if [[ "$cmd" == "sudo bash ~/restore-runner.sh "* ]]; then
  printf '%s\n' "$cmd" >> "$STUB_STATE/run.log"
  ( cd "$FAKE_HOME" && for f in *; do
      [[ -e "$f" ]] || continue
      printf '%s %s %s\n' "$(stat -c %a "$f")" "$f" "$(sha256sum "$f" | awk '{print $1}')"
    done ) > "$STUB_STATE/snapshot.log"
  if [[ "${STUB_RUN_DROP:-}" == 1 ]]; then
    touch "$STUB_STATE/dropped"
    exit 255
  fi
  rc="${STUB_RUN_RC:-0}"
  if [[ "$rc" == 0 || "$rc" == 2 ]]; then
    re='~/([0-9]{8}-[0-9]{6}\.tar\.gz)( |$)'
    [[ "$cmd" =~ $re ]] && rm -f -- "$FAKE_HOME/${BASH_REMATCH[1]}"
  fi
  exit "$rc"
fi
if [[ "$cmd" == *sudo* ]]; then
  echo "stub ssh: refusing to run a sudo command: $cmd" >&2
  printf '%s\n' "$cmd" >> "$STUB_STRAY"
  exit 99
fi
if [[ -n "${STUB_SSH_NOISE:-}" ]]; then echo "$STUB_SSH_NOISE"; fi
if [[ "${STUB_DROP_AFTER_MV:-}" == 1 && "$cmd" == *"mv -f"* ]]; then
  ( cd "$FAKE_HOME" && HOME="$FAKE_HOME" bash -c "$cmd" )
  touch "$STUB_STATE/dropped"
  exit 255
fi
cd "$FAKE_HOME" && HOME="$FAKE_HOME" exec bash -c "$cmd"
STUB

# Fake scp: copies <src> to fakehost:<name> as <fake home>/<name>, appending
# its argv to scp.log. Writing into an existing file keeps that file's mode,
# as scp does. STUB_SCP_CORRUPT=1 appends a byte to the archive's copy.
cat > "$BIN/scp" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_STATE/scp.log"
[[ -e "$STUB_STATE/dropped" ]] && exit 255
pos=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) shift 2 ;;
    -q) shift ;;
    -*) echo "stub scp: unexpected option $1" >&2; exit 98 ;;
    *) pos+=("$1"); shift ;;
  esac
done
[[ ${#pos[@]} -eq 2 ]] || { echo "stub scp: want 2 paths, got ${#pos[@]}" >&2; exit 98; }
src="${pos[0]}" dst="${pos[1]}"
[[ "$dst" == fakehost:* ]] || { echo "stub scp: unexpected target '$dst'" >&2; exit 98; }
name="${dst#fakehost:}"
[[ -n "$name" && "$name" != */* ]] || { echo "stub scp: target not in home: '$name'" >&2; exit 98; }
if [[ -e "$FAKE_HOME/$name" ]]; then cat "$src" > "$FAKE_HOME/$name"
else cp "$src" "$FAKE_HOME/$name"; fi
if [[ "${STUB_SCP_CORRUPT:-}" == 1 && "$name" == *.tar.gz.part ]]; then
  printf 'x' >> "$FAKE_HOME/$name"
fi
STUB
chmod +x "$BIN/ssh" "$BIN/scp"
export PATH="$BIN:$PATH"

# Guard: never let a test reach a real ssh or scp.
for tool in ssh scp; do
  if [[ "$(command -v "$tool")" != "$BIN/$tool" ]]; then
    echo "ABORT: $tool resolves to '$(command -v "$tool")', not the stub in $BIN" >&2
    exit 1
  fi
done

# --- helpers --------------------------------------------------------------------

ARC=20261201-030405.tar.gz
printf 'fake archive bytes\n' > "$LOCAL/$ARC"
# 0644 on purpose: the remote copy must end 0600 whatever the local mode.
chmod 644 "$LOCAL/$ARC"
ARC_SUM="$(sha256sum "$LOCAL/$ARC" | awk '{print $1}')"
RUNNER_SUM="$(sha256sum "$REPO/remote/restore-runner.sh" | awk '{print $1}')"

reset_state() {
  rm -rf "$STATE" "$FAKE_HOME"
  mkdir -p "$STATE" "$FAKE_HOME"
}

# The script refuses unless stdin is a terminal, so runs go through a pty
# (util-linux `script`).
if ! SHELL=/bin/bash script -qec true /dev/null < /dev/null > /dev/null 2>&1; then
  echo "ABORT: these tests need util-linux 'script' to run the script under a pty" >&2
  exit 1
fi

# run_script [args...]: run the temp copy from $LOCAL (so a relative archive
# path is resolved against the caller's directory), stdin a pty. Sets RC;
# output in $T_TMP/out.txt and $T_TMP/err.txt.
run_script() {
  RC=0
  local a cmd
  cmd="cd $(printf %q "$LOCAL") && exec bash $(printf %q "$REPO/restore-host-backup.sh")"
  for a in "$@"; do cmd+=" $(printf %q "$a")"; done
  cmd+=" > $(printf %q "$T_TMP/out.txt") 2> $(printf %q "$T_TMP/err.txt")"
  SHELL=/bin/bash script -qec "$cmd" /dev/null < /dev/null > "$T_TMP/pty.txt" 2>&1 || RC=$?
}

# run_script_notty [args...]: the same with stdin /dev/null (not a terminal).
run_script_notty() {
  RC=0
  ( cd "$LOCAL" && bash "$REPO/restore-host-backup.sh" "$@" ) \
    > "$T_TMP/out.txt" 2> "$T_TMP/err.txt" < /dev/null || RC=$?
}

home_listing() { ( cd "$FAKE_HOME" && ls -A ); }

# --- refused before any connection ------------------------------------------------

reset_state
run_script
t_eq "$RC" 1 "no arguments: exit 1"
t_grep 'usage' "$T_TMP/err.txt" "no arguments: usage"
t_nofile "$STATE/ssh.log" "no arguments: no ssh call"

reset_state
printf 'x\n' > "$LOCAL/backup.tar.gz"
run_script backup.tar.gz
t_eq "$RC" 1 "bad name: exit 1"
t_grep 'bad archive name' "$T_TMP/err.txt" "bad name: says so"
t_nofile "$STATE/ssh.log" "bad name: no ssh call"

reset_state
run_script 20261202-030405.tar.gz
t_eq "$RC" 1 "missing file: exit 1"
t_grep 'no such file' "$T_TMP/err.txt" "missing file: says so"
t_nofile "$STATE/ssh.log" "missing file: no ssh call"

reset_state
mkdir -p "$LOCAL/dir/20261203-030405.tar.gz"
run_script dir/20261203-030405.tar.gz
t_eq "$RC" 1 "directory: exit 1"
t_nofile "$STATE/ssh.log" "directory: no ssh call"

reset_state
run_script "$ARC" etc bogus
t_eq "$RC" 1 "unknown phase: exit 1"
t_grep "unknown phase 'bogus'" "$T_TMP/err.txt" "unknown phase: named"
t_nofile "$STATE/ssh.log" "unknown phase: no ssh call"

reset_state
run_script "$ARC" --root
t_eq "$RC" 1 "option-like phase: exit 1"
t_nofile "$STATE/ssh.log" "option-like phase: no ssh call"

reset_state
run_script "$ARC" etc etc
t_eq "$RC" 1 "phase named twice: exit 1"
t_grep "named twice" "$T_TMP/err.txt" "phase named twice: says so"
t_nofile "$STATE/ssh.log" "phase named twice: no ssh call"

# Validation runs before ssh-lib.sh (and so .env) is sourced: with no .env at
# all, a bad name still gets the validation message.
mv "$REPO/.env" "$REPO/env.aside"
reset_state
run_script backup.tar.gz
t_eq "$RC" 1 "no .env, bad name: exit 1"
t_grep 'bad archive name' "$T_TMP/err.txt" "no .env, bad name: validated first"
t_nogrep '\.env' "$T_TMP/err.txt" "no .env, bad name: .env never consulted"
mv "$REPO/env.aside" "$REPO/.env"

# Not a terminal (a pipe, cron, an agent session): refused before .env is
# read or anything leaves this machine.
reset_state
run_script_notty "$ARC" etc
t_eq "$RC" 1 "no tty: exit 1"
t_grep 'not a tty' "$T_TMP/err.txt" "no tty: says so"
t_nofile "$STATE/ssh.log" "no tty: no ssh call"
t_nofile "$STATE/scp.log" "no tty: nothing uploaded"

# --- host unreachable from the start ------------------------------------------------

# Nothing was sent, so there is nothing to warn about (the usual case before
# the HostName points at a new box).
reset_state
touch "$STATE/dropped"
run_script "$ARC" etc
t_eq "$([[ $RC -ne 0 ]] && echo nonzero)" nonzero "unreachable: nonzero exit"
t_nogrep 'WARNING' "$T_TMP/err.txt" "unreachable: no false leftover warning"
t_nofile "$STATE/scp.log" "unreachable: nothing uploaded"
t_nofile "$STATE/run.log" "unreachable: runner never started"

# --- happy path -------------------------------------------------------------------

# Phases named out of order are put back into table order. A relative path is
# resolved against the caller's directory.
reset_state
mkdir -p "$LOCAL/archive/2026-12-01"
cp -p "$LOCAL/$ARC" "$LOCAL/archive/2026-12-01/$ARC"
run_script "archive/2026-12-01/$ARC" home etc
t_eq "$RC" 0 "happy: exit 0"
# The client address is the remote shell's to expand (sudo drops
# SSH_CONNECTION): it must reach the host as the literal expansion.
t_eq "$(cat "$STATE/run.log" 2>/dev/null)" 'sudo bash ~/restore-runner.sh --client-addr "${SSH_CONNECTION%% *}" ~/'"$ARC etc home" \
  "happy: run line (client address left for the remote shell)"
t_grep '^  ssh -o ControlMaster=no -o ControlPath=none fakehost$' "$T_TMP/out.txt" \
  "happy: names the non-multiplexed login to open when services restarts ssh"
t_eq "$(grep -n -E 'ControlMaster=no|starting the restore runner' "$T_TMP/out.txt" | cut -d: -f2- | sed -E 's/.*(ControlMaster=no|starting).*/\1/' | tr '\n' ,)" \
  "ControlMaster=no,starting," "happy: ...before the session starts"
t_eq "$(grep -c '' "$STATE/run.log" 2>/dev/null)" 1 "happy: one run session"
t_grep "^600 $ARC $ARC_SUM\$" "$STATE/snapshot.log" "happy: archive in home at run time, 0600, intact"
t_grep "^600 restore-runner.sh $RUNNER_SUM\$" "$STATE/snapshot.log" "happy: runner in home at run time, 0600, intact"
t_nogrep '\.part' "$STATE/snapshot.log" "happy: no .part at run time"
t_eq "$(grep -c '' "$STATE/snapshot.log" 2>/dev/null)" 2 "happy: nothing else in home at run time"
t_eq "$(home_listing)" "" "happy: home empty afterwards"
t_nogrep 'WARNING' "$T_TMP/err.txt" "happy: no leftover warning"
t_grep 'ControlPath=' "$STATE/scp.log" "happy: scp reuses the shared connection"
t_grep ' -t fakehost sudo bash' "$STATE/ssh.log" "happy: run line has a tty"

# No phases named: the runner offers every phase; no trailing space.
reset_state
run_script "$LOCAL/$ARC"
t_eq "$RC" 0 "all phases: exit 0"
t_eq "$(cat "$STATE/run.log" 2>/dev/null)" 'sudo bash ~/restore-runner.sh --client-addr "${SSH_CONNECTION%% *}" ~/'"$ARC" "all phases: run line"

# --- checksum mismatch --------------------------------------------------------------

reset_state
STUB_SCP_CORRUPT=1 run_script "$ARC" etc
t_eq "$RC" 1 "mismatch: exit 1"
t_grep 'CHECKSUM MISMATCH' "$T_TMP/err.txt" "mismatch: says so"
t_nofile "$STATE/run.log" "mismatch: runner never started"
t_eq "$(home_listing)" "" "mismatch: corrupted upload removed"

# --- the runner refuses --------------------------------------------------------------

# The runner exits 1 before staging, so the archive is still in the home: the
# script removes it (as the user) and reports the refusal.
reset_state
STUB_RUN_RC=1 run_script "$ARC" etc
t_eq "$RC" 1 "refused: exit 1"
t_file "$STATE/run.log" "refused: runner was started"
t_eq "$(home_listing)" "" "refused: uploads removed"
t_nogrep 'WARNING' "$T_TMP/err.txt" "refused: no leftover warning"
t_grep 'refused before writing' "$T_TMP/err.txt" "refused: reported as a refusal"
t_grep 'nothing written by the phase that refused' "$T_TMP/err.txt" "refused: says the refusing phase wrote nothing"

# A failed, rolled-back phase passes the runner's exit code through.
reset_state
STUB_RUN_RC=2 run_script "$ARC" etc
t_eq "$RC" 2 "rolled back: exit 2"
t_grep 'failed after writing' "$T_TMP/err.txt" "rolled back: reported as a failure after writing"
t_grep 'what stays' "$T_TMP/err.txt" "rolled back: points at what the rollback could not undo"
t_nogrep 'a phase failed and was rolled back;' "$T_TMP/err.txt" "rolled back: no blanket rolled-back claim"
t_eq "$(home_listing)" "" "rolled back: uploads removed"

# --- interrupted after upload ------------------------------------------------------

# The connection drops during the session and stays down: the uploads cannot
# be removed, so the warning names both and gives the line to remove them.
reset_state
STUB_RUN_DROP=1 run_script "$ARC" etc home
t_eq "$RC" 255 "dropped: exit 255"
t_grep "~/$ARC" "$T_TMP/err.txt" "dropped: warning names the archive"
t_grep "~/restore-runner.sh" "$T_TMP/err.txt" "dropped: warning names the runner"
t_grep "rm -f ~/$ARC ~/$ARC.part ~/restore-runner.sh ~/restore-runner.sh.part\$" "$T_TMP/err.txt" "dropped: prints the rm line"
t_file "$FAKE_HOME/$ARC" "dropped: archive still in home (as the warning says)"

# --- re-run over the leftovers ------------------------------------------------------

# Re-running with the same archive over what the dropped run left behind (and
# a stale .part) works and leaves the home clean.
rm -f "$STATE/dropped" "$STATE/run.log"
printf 'stale\n' > "$FAKE_HOME/$ARC.part"
run_script "$ARC" etc home
t_eq "$RC" 0 "re-run: exit 0"
t_eq "$(cat "$STATE/run.log" 2>/dev/null)" 'sudo bash ~/restore-runner.sh --client-addr "${SSH_CONNECTION%% *}" ~/'"$ARC etc home" "re-run: run line"
t_grep "^600 $ARC $ARC_SUM\$" "$STATE/snapshot.log" "re-run: fresh archive at run time"
t_eq "$(home_listing)" "" "re-run: home empty afterwards"
t_nogrep 'WARNING' "$T_TMP/err.txt" "re-run: no leftover warning"

# --- more failure shapes -------------------------------------------------------------

# The connection drops right after the renames: the warning must still name
# the final-name archive copy (it names all four, unverified).
reset_state
STUB_DROP_AFTER_MV=1 run_script "$ARC" etc
t_eq "$RC" 255 "drop after rename: exit 255"
t_file "$FAKE_HOME/$ARC" "drop after rename: archive at its final name"
t_nofile "$STATE/run.log" "drop after rename: runner never started"
t_grep "rm -f ~/$ARC ~/$ARC.part ~/restore-runner.sh ~/restore-runner.sh.part\$" "$T_TMP/err.txt" \
  "drop after rename: rm line names all four"

# Remote output that is not one of the four names (a login banner) is not a
# leftover.
reset_state
STUB_SSH_NOISE="Welcome to the fake host" run_script "$ARC" etc
t_eq "$RC" 0 "banner: exit 0"
t_eq "$(home_listing)" "" "banner: home empty afterwards"
t_nogrep 'WARNING' "$T_TMP/err.txt" "banner: no false leftover warning"

# A directory at the final archive name is refused, not moved into.
reset_state
mkdir "$FAKE_HOME/$ARC"
run_script "$ARC" etc
t_eq "$([[ $RC -ne 0 ]] && echo nonzero)" nonzero "dir at final name: nonzero exit"
t_nofile "$STATE/run.log" "dir at final name: runner never started"
t_eq "$(ls -A "$FAKE_HOME/$ARC" 2>/dev/null)" "" "dir at final name: nothing moved into it"
t_grep "^  ~/$ARC\$" "$T_TMP/err.txt" "dir at final name: warning names what is left"

# No case ever let a sudo command other than the run line through.
t_nofile "$T_TMP/stray.log" "no stray sudo"

t_done
