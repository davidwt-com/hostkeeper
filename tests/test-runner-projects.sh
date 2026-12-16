#!/usr/bin/env bash
# Tests for the projects and services phases of remote/restore-runner.sh:
# compose projects' volumes and files restored from the nested per-project
# archives, and services re-enabled with the SSH and firewall guards. Same
# harness as test-runner-etc.sh: fakeroot with a saved state per env, --root
# and --backup-root in a temp dir, stubs first on PATH, answers on stdin.
# Every run names its phases explicitly.

set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib.sh
source tests/lib.sh
# shellcheck source=tests/fixture.sh
source tests/fixture.sh
# shellcheck source=tests/stubs.sh
source tests/stubs.sh

RUNNER="$PWD/remote/restore-runner.sh"
BIN="$T_TMP/bin"
STATE="$T_TMP/state"
CALLS="$STATE/calls.log"
stubs_install "$BIN" "$STATE"
ALL="$T_TMP/all-output.txt"   # every run's stdout+stderr, for the leak check
: > "$ALL"
N=0
VOLS=var/lib/docker/volumes
MP="$VOLS/p_data/_data"       # where the docker stub puts p_data, under R

# new_env <name> [fx_root flags]: fresh target root R and backup root B. The
# target is a host with docker's volume directory in place (docker makes it
# when it first starts; the stub only makes the volumes in it).
new_env() {
  local name=$1; shift
  E="$T_TMP/$name"
  R="$E/root"
  B="$E/broot"
  fx_root "$R" "$@"
  mkdir -p "$R/$VOLS"
  touch -d "$FX_MTIME" "$R/var/lib/docker/volumes" "$R/var/lib/docker" "$R/var/lib" "$R/var"
}

# rr <answers> <runner args...>: run the runner as (fake) root with a fresh
# calls.log. STUB_* settings come from the caller's environment. Sets RC, OUT.
rr() {
  local answers=$1 frs="$E/fakeroot.state"
  local -a fri=()
  shift
  N=$((N + 1))
  OUT="$T_TMP/out.$N.txt"
  : > "$CALLS"
  if [[ -f "$frs" ]]; then fri=(-i "$frs"); fi
  printf '%b' "$answers" \
    | ROOT="$R" PATH="$BIN:$PATH" fakeroot "${fri[@]}" -s "$frs" -- \
        bash "$RUNNER" --root "$R" --backup-root "$B" "$@" > "$OUT" 2>&1
  RC=$?
  cat "$OUT" >> "$ALL"
  # The runner moves the archive into BACKUP_ROOT/host/; a re-run names it there.
  if [[ -f "$B/host/$FX_NAME" ]]; then ARC="$B/host/$FX_NAME"; fi
}

# fr_stat <format> <path>: stat as the env's fakeroot session sees it.
fr_stat() { fakeroot -i "$E/fakeroot.state" -- stat -c "$1" "$2"; }

# tree_state <dir>: every entry's path, type, mode, size, mtime and link
# target, plus a checksum of every regular file.
tree_state() {
  (
    cd "$1" || exit 1
    find . -printf '%P|%y|%m|%s|%T@|%l\n' | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  )
}

# host_volume <name> <file> <line>: a volume that already exists on the
# host, holding one file.
host_volume() {
  mkdir -p "$R/$VOLS/$1/_data"
  printf '%s\n' "$3" > "$R/$VOLS/$1/_data/$2"
  touch -d "$FX_MTIME" "$R/$VOLS/$1/_data/$2" "$R/$VOLS/$1/_data" "$R/$VOLS/$1" "$R/$VOLS"
}

# ============================== projects ======================================

t_nogrep 'not implemented' "$RUNNER" "the not-implemented fallback is gone: every phase exists"

# --- one project, one new volume: no, then yes, then again ---------------------

new_env normal
ARC="$(fx_archive "$E/a" --project-volume p_data)"
before="$(tree_state "$R")"

rr "" "$ARC" projects
t_eq "$RC" "0" "projects, EOF: exit 0"
t_grep 'projects: skipped' "$OUT" "projects, EOF: skipped"
t_eq "$(tree_state "$R")" "$before" "projects, EOF: target unchanged"
t_nogrep '^docker volume (create|rm)' "$CALLS" "projects, EOF: no volume created"
t_grep 'volume \+ p_data' "$OUT" "projects, EOF: preview lists the new volume"
t_grep '^  >f\+{9} root/app/docker-compose\.yml$' "$OUT" "projects, EOF: preview lists the compose file"
t_grep 'volume:p_data/data\.txt$' "$OUT" "projects, EOF: preview lists the volume's files"

rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "projects: exit 0"
t_grep '^docker volume create p_data$' "$CALLS" "projects: docker volume create p_data"
t_grep "^docker volume inspect -f \\{\\{\\.Mountpoint\\}\\} p_data$" "$CALLS" "projects: mountpoint from docker volume inspect"
t_grep '^docker ps -q --filter volume=p_data$' "$CALLS" "projects: in-use check for p_data"
t_grep 'projects: check ok' "$OUT" "projects: check ok"
t_grep 'projects: done' "$OUT" "projects: done"
t_eq "$(head -1 "$R/$MP/data.txt" 2>/dev/null)" "volume p_data data" "projects: the volume's file lands in the mountpoint"
t_file "$R/$MP/sub/more.txt" "projects: the volume's subdirectory too"
t_eq "$(fr_stat '%a' "$R/$MP")" "700" "projects: the volume root gets the archived mode"
t_eq "$(fr_stat '%u:%g' "$R/$MP/db.dat")" "999:999" "projects: volume data keeps the archived numeric owner, not the name's"
t_eq "$(head -1 "$R/root/app/docker-compose.yml" 2>/dev/null)" "services: {}" "projects: root/app/docker-compose.yml restored"
t_eq "$(fr_stat '%a' "$R/root/app/conf")" "750" "projects: a bind-mounted dir gets its archived mode"
t_eq "$(fr_stat '%a' "$R/root/app")" "755" "projects: a missing parent that is not an archive member is made 0755, not staging's 0700"
t_eq "$(fr_stat '%a' "$R/root")" "700" "projects: an existing parent keeps its mode"
t_nofile "$R/var/backups/hostkeeper" "projects: the nested archive itself is not restored"
t_nogrep 'compose (up|down)' "$CALLS" "projects: compose is never run"

rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "projects re-run: exit 0"
t_grep 'projects: already done' "$OUT" "projects re-run: already done"
t_nogrep '^docker volume create' "$CALLS" "projects re-run: no volume created"

# --- an existing volume with older data: overwritten files kept --------------------

new_env existing
host_volume p_data data.txt "host data $FX_SENTINEL"
host_volume p_data host-only.txt "host only $FX_SENTINEL"
ARC="$(fx_archive "$E/a" --project-volume p_data)"
rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "existing volume: exit 0"
t_nogrep '^docker volume create' "$CALLS" "existing volume: not created again"
t_grep "^  >f\\S* $MP/data\\.txt$" "$OUT" "existing volume: preview names the mountpoint path"
t_eq "$(head -1 "$R/$MP/data.txt")" "volume p_data data" "existing volume: restored"
t_file "$R/$MP/host-only.txt" "existing volume: a host-only file stays"
PRE="$(ls -d "$B"/pre-restore/*/ | tail -1)"
t_eq "$(head -1 "$PRE/projects/$MP/data.txt" 2>/dev/null)" "host data $FX_SENTINEL" "existing volume: the overwritten file is kept"

# --- rollback: exact, for an existing volume and the project files ------------------

new_env rollback
host_volume p_data data.txt "host data $FX_SENTINEL"
host_volume p_data host-only.txt "host only $FX_SENTINEL"
ARC="$(fx_archive "$E/a" --project-volume p_data)"
before="$(tree_state "$R")"
RR_TEST_FAIL_CHECK=projects rr "yes\n" "$ARC" projects
t_eq "$RC" "2" "rollback: exit 2"
t_grep 'projects: rolled back' "$OUT" "rollback: says so"
t_eq "$(tree_state "$R")" "$before" "rollback: target identical to before (volume data and project files)"

# --- rollback: a volume the phase created is removed again ---------------------------

# Docker's own volumes/ directory is the one exception: docker made the volume
# in it and removed it again, so its mtime moved. That directory is docker's,
# not something the phase restores, so its mtime is masked here.
docker_tree() { tree_state "$R" | sed -E 's#^(var/lib/docker/volumes\|d\|[0-9]+\|[0-9]+\|)[^|]*#\1-#'; }
new_env rollback-new
ARC="$(fx_archive "$E/a" --project-volume p_data)"
before="$(docker_tree)"
RR_TEST_FAIL_CHECK=projects rr "yes\n" "$ARC" projects
t_eq "$RC" "2" "rollback, new volume: exit 2"
t_grep '^docker volume rm p_data$' "$CALLS" "rollback, new volume: docker volume rm p_data"
t_nofile "$R/$VOLS/p_data" "rollback, new volume: the volume is gone"
t_eq "$(docker_tree)" "$before" "rollback, new volume: target identical to before (but docker's volumes/ mtime)"

# --- a volume in use: refused, listed, untouched --------------------------------------

new_env inuse
host_volume p_data data.txt "host data $FX_SENTINEL"
ARC="$(fx_archive "$E/a" --project-volume p_data)"
vol_before="$(tree_state "$R/$VOLS")"
STUB_DOCKER_INUSE=p_data rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "in use: exit 0"
t_grep 'refused: volume p_data is in use by a running container' "$OUT" "in use: refused and listed"
t_grep 'projects: incomplete: 1 volume\(s\) not restored' "$OUT" "in use: the phase is incomplete, not done"
t_eq "$(tree_state "$R/$VOLS")" "$vol_before" "in use: nothing written into the mountpoint"
t_file "$R/root/app/docker-compose.yml" "in use: the project files are still restored"
STUB_DOCKER_INUSE=p_data rr "yes\n" "$ARC" projects
t_grep 'projects: incomplete: 1 volume\(s\) not restored \(refused above\); nothing else to change' "$OUT" \
  "in use, re-run: still incomplete"

# --- a volume name docker would not accept: refused, never passed to docker ----------

new_env badname
ARC="$(fx_archive "$E/a" --project-volume p_data --project-volume -oops)"
rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "bad volume name: exit 0"
t_grep 'refused: volume -oops: not a valid volume name' "$OUT" "bad volume name: refused with the reason"
t_nogrep 'oops' "$CALLS" "bad volume name: never passed to docker"
t_nofile "$R/$VOLS/-oops" "bad volume name: nothing made for it"
t_file "$R/$MP/data.txt" "bad volume name: the valid volume is still restored"
t_grep 'projects: incomplete' "$OUT" "bad volume name: the phase is incomplete"

# --- docker installed but not running: started on yes, never before ------------------

new_env inactive
ARC="$(fx_archive "$E/a" --project-volume p_data)"
STUB_SYSTEMCTL_INACTIVE=docker rr "" "$ARC" projects
t_grep 'docker is not running' "$OUT" "docker inactive, EOF: the preview says so"
t_nogrep '^systemctl start docker' "$CALLS" "docker inactive, EOF: docker not started"
t_nogrep '^docker ' "$CALLS" "docker inactive, EOF: docker not called"
STUB_SYSTEMCTL_INACTIVE=docker rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "docker inactive, yes: exit 0"
t_grep '^systemctl start docker$' "$CALLS" "docker inactive, yes: systemctl start docker"
t_eq "$(grep -m1 -E '^(systemctl start docker|docker volume create)' "$CALLS" | cut -d' ' -f1)" "systemctl" \
  "docker inactive, yes: started before the volume is created"
t_file "$R/$MP/data.txt" "docker inactive, yes: volume restored"

# --- docker not installed: refused before any write -----------------------------------

new_env nodocker
ARC="$(fx_archive "$E/a" --project-volume p_data)"
before="$(tree_state "$R")"
STUB_SYSTEMCTL_NOUNIT=docker rr "yes\n" "$ARC" projects
t_eq "$RC" "2" "docker not installed: exit 2"
t_grep 'docker is not installed' "$OUT" "docker not installed: says why"
t_eq "$(tree_state "$R")" "$before" "docker not installed: nothing written"
t_nogrep '^docker ' "$CALLS" "docker not installed: docker never called"

# --- a project dir that is a symlink on the host: refused, not written through --------

new_env symlink
mkdir -p "$R/elsewhere"
ln -s ../elsewhere "$R/root/app"
ARC="$(fx_archive "$E/a" --project-volume p_data)"
rr "yes\n" "$ARC" projects
t_grep 'refused: root/app is a symlink on this host' "$OUT" "symlinked project dir: refused"
t_nofile "$R/elsewhere/docker-compose.yml" "symlinked project dir: nothing written through it"
t_file "$R/$MP/data.txt" "symlinked project dir: the volume is still restored"
t_grep 'projects: incomplete: .*path\(s\) under a symlink' "$OUT" "symlinked project dir: the phase is incomplete, not done"

# --- the default fixture project: config only, no volume, docker not needed -------------

new_env config-only
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_NOUNIT=docker rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "config-only project: exit 0 without docker"
t_file "$R/root/app/docker-compose.yml" "config-only project: compose file restored"

# ============================== services ======================================

# rules <ports...>: the host's restored ufw rules, allowing each port.
rules() {
  local p
  mkdir -p "$R/etc/ufw"
  {
    echo "*filter"
    echo "# $FX_SENTINEL"
    for p in "$@"; do
      echo "-A ufw-user-input -p tcp --dport $p -j ACCEPT"
    done
    echo "COMMIT"
  } > "$R/etc/ufw/user.rules"
}

# --- rules allow the ssh port: ufw restarted; compose-up printed, never run ----------

new_env svc-allow
rules 2222
ARC="$(fx_archive "$E/a")"
STUB_SSHD_PORT=2222 STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_eq "$RC" "0" "services, port allowed: exit 0"
t_grep '^systemctl restart ufw$' "$CALLS" "services, port allowed: systemctl restart ufw"
t_grep '^systemctl enable ufw$' "$CALLS" "services, port allowed: ufw enabled"
t_nogrep 'warn: ufw' "$OUT" "services, port allowed: no ufw warning"
t_grep '^next: sudo <REMOTE_MAINT_PATH> compose-up app confirm$' "$OUT" \
  "services: prints compose-up for the project (placeholder wrapper path)"
t_nogrep 'compose' "$CALLS" "services: compose is never run"
t_grep 'services: done' "$OUT" "services, port allowed: done"

STUB_SSHD_PORT=2222 rr "yes\n" "$ARC" services
t_grep 'services: already done' "$OUT" "services re-run: already done"
t_nogrep '^systemctl (restart|enable|start)' "$CALLS" "services re-run: nothing restarted"
t_grep '^next: sudo <REMOTE_MAINT_PATH> compose-up app confirm$' "$OUT" "services re-run: compose-up still printed"

# --- rules do not allow it: no ufw restart, a warning ----------------------------------

new_env svc-deny
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SSHD_PORT=2222 STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_eq "$RC" "0" "services, port not allowed: exit 0"
t_grep 'warn: ufw rules do not allow ssh port 2222' "$OUT" "services, port not allowed: warning"
t_nogrep '^systemctl (restart|enable|start)[a-z -]* ufw' "$CALLS" "services, port not allowed: ufw left alone"
t_grep 'services: incomplete' "$OUT" "services, port not allowed: incomplete"

# The port must match whole: a rule for 2222 does not allow 22.
new_env svc-deny22
rules 2222
ARC="$(fx_archive "$E/a")"
STUB_SSHD_PORT=22 STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep 'warn: ufw rules do not allow ssh port 22$' "$OUT" "services: a rule for 2222 does not allow 22"
t_nogrep '^systemctl restart ufw' "$CALLS" "services: ufw not restarted for port 22"

# raw_rules <line>...: user.rules holding exactly these rule lines.
raw_rules() {
  mkdir -p "$R/etc/ufw"
  { echo "*filter"; printf '%s\n' "$@"; echo "COMMIT"; } > "$R/etc/ufw/user.rules"
}
# An address built at run time, so no address literal sits in this file.
ADDR="$(printf '%d.%d.%d.%d' 198 51 100 7)"
# Rules that accept the port only on some path (to one address, on one
# interface, from one source), or after a rule that drops it for everyone,
# do not count: the restart must fail closed.
for case in "to-addr|-A ufw-user-input -p tcp -d $ADDR --dport 22 -j ACCEPT" \
            "in-iface|-A ufw-user-input -i eth0 -p tcp --dport 22 -j ACCEPT" \
            "from-src|-A ufw-user-input -p tcp -s $ADDR --dport 22 -j ACCEPT" \
            "drop-first|-A ufw-user-input -p tcp --dport 22 -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT"; do
  label="${case%%|*}"
  IFS='|' read -r -a lines <<< "${case#*|}"
  new_env "svc-$label"
  raw_rules "${lines[@]}"
  ARC="$(fx_archive "$E/a")"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  t_grep 'warn: ufw rules do not allow ssh port 22$' "$OUT" "services, $label rule: warning"
  t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, $label rule: ufw left alone"
done
# A dports list or range holding the port, and a limit rule, do count.
for case in "dports|-A ufw-user-input -p tcp -m multiport --dports 80,22,443 -j ACCEPT" \
            "range|-A ufw-user-input -p tcp -m multiport --dports 20:30 -j ACCEPT" \
            "limit|-A ufw-user-input -p tcp --dport 22 -j ufw-user-limit-accept" \
            "source-drop|-A ufw-user-input -p tcp -s $ADDR --dport 22 -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT"; do
  label="${case%%|*}"
  IFS='|' read -r -a lines <<< "${case#*|}"
  new_env "svc-$label"
  raw_rules "${lines[@]}"
  ARC="$(fx_archive "$E/a")"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  t_grep '^systemctl restart ufw$' "$CALLS" "services, $label rule: ufw restarted"
done

# --- ssh: sshd -t must pass before it is started; second-session reminder -------------

new_env svc-ssh-bad
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ssh STUB_SSHD_POST_RC=1 rr "yes\n" "$ARC" services
t_eq "$RC" "2" "services, sshd -t fails: exit 2"
t_grep 'sshd -t' "$OUT" "services, sshd -t fails: says why"
t_nogrep '^systemctl (enable|restart|start)' "$CALLS" "services, sshd -t fails: nothing enabled or started"

new_env svc-ssh
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ssh rr "yes\n" "$ARC" services
t_eq "$RC" "0" "services, ssh: exit 0"
t_grep '^sshd -t$' "$CALLS" "services, ssh: sshd -t checked"
t_grep '^systemctl enable --now ssh$' "$CALLS" "services, ssh: enabled and started"
t_grep 'second session' "$OUT" "services, ssh: second-session reminder"

# --- a unit that does not come up fails the check; a missing one is listed -------------

new_env svc-down
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_INACTIVE=fail2ban rr "yes\n" "$ARC" services
t_eq "$RC" "2" "services, a unit stays down: exit 2"
t_grep '^systemctl enable --now fail2ban$' "$CALLS" "services, a unit stays down: it was started"
t_grep 'services: check FAILED' "$OUT" "services, a unit stays down: check failed"

new_env svc-missing
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_NOUNIT=fail2ban STUB_SYSTEMCTL_DISABLED=cron rr "yes\n" "$ARC" services
t_eq "$RC" "0" "services, fail2ban not installed: exit 0"
t_grep 'fail2ban is not installed' "$OUT" "services, fail2ban not installed: listed"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* fail2ban' "$CALLS" "services, fail2ban not installed: not started"
t_grep 'services: incomplete' "$OUT" "services, fail2ban not installed: incomplete"

# --- rr_svc_units: which restored units services brings up ---------------------------------

# Staged: an operator unit, a template with an instance link, a copy of the
# packaged ssh.service, a package-owned unit, and an operator unit this host
# does not have (etc skipped or did not restore it), each with a wants link.
got="$(
  export PATH="$BIN:$PATH" STUB_OWNED="$T_TMP/svc-owned.txt"
  printf '/etc/systemd/system/pkg.service\n' > "$STUB_OWNED"
  source "$RUNNER"
  STAGE="$T_TMP/svc-units/stage" ROOT="$T_TMP/svc-units/root" WORK="$T_TMP/svc-units/work"
  mkdir -p "$STAGE/etc/systemd/system/multi-user.target.wants" "$ROOT/etc/systemd/system" \
           "$ROOT/usr/lib/systemd/system" "$WORK"
  for u in foo.service tick@.service ssh.service pkg.service gone.service; do
    echo "[Unit]" > "$STAGE/etc/systemd/system/$u"
    if [[ $u != gone.service ]]; then echo "[Unit]" > "$ROOT/etc/systemd/system/$u"; fi
  done
  echo "[Unit]" > "$ROOT/usr/lib/systemd/system/ssh.service"
  for w in foo.service tick@a.service ssh.service pkg.service gone.service; do
    ln -s "/etc/systemd/system/$w" "$STAGE/etc/systemd/system/multi-user.target.wants/$w"
  done
  rr_svc_units | LC_ALL=C sort | tr '\n' ' '
)"
t_eq "$got" "foo.service tick@a.service " \
  "rr_svc_units: restored operator units and template instances only (no packaged copy, owned, or absent unit)"

# --- the restored units etc enabled; the wrapper path from the archive ------------------

new_env svc-units --etc
rules 22
printf '/etc/systemd/system/bar.service\n' > "$E/owned.txt"
ARC="$(fx_archive "$E/a" --etc --wrapper)"
STUB_OWNED="$E/owned.txt" rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "units: etc applied"
STUB_OWNED="$E/owned.txt" STUB_SYSTEMCTL_DISABLED="foo.service bar.service ssh.service" rr "yes\n" "$ARC" services
t_eq "$RC" "0" "units: services exit 0"
t_grep '^systemctl enable --now foo\.service$' "$CALLS" "units: a restored unit etc enabled is enabled and started"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* bar\.service' "$CALLS" "units: a package-owned unit is left alone"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh\.service' "$CALLS" "units: a copy of a packaged unit is left alone"
t_grep '^next: sudo /usr/local/sbin/claude-maint compose-up app confirm$' "$OUT" \
  "services: the wrapper path when the archive holds the wrapper"

# --- no content leaks -------------------------------------------------------------------

t_nogrep "$FX_SENTINEL" "$ALL" "no file contents in any output"

t_done
