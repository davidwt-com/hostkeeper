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
RR_ARGS=()                    # extra runner options for every run (services sets them)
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
        bash "$RUNNER" --root "$R" --backup-root "$B" ${RR_ARGS[@]+"${RR_ARGS[@]}"} "$@" > "$OUT" 2>&1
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
t_eq "$(grep -n -E 'removed volume p_data|projects: rolled back' "$OUT" | cut -d: -f2- | sed -E 's/^projects: (removed volume|rolled back).*/\1/' | tr '\n' ,)" \
  "removed volume,rolled back," "rollback, new volume: the volume is removed before the rollback is reported"
t_grep 'projects: rolled back; the target is as it was before this phase' "$OUT" "rollback, new volume: as it was (docker was already running)"
# Docker started by this run stays running: said, and no "as it was".
new_env rollback-started
ARC="$(fx_archive "$E/a" --project-volume p_data)"
STUB_SYSTEMCTL_INACTIVE=docker RR_TEST_FAIL_CHECK=projects rr "yes\n" "$ARC" projects
t_eq "$RC" "2" "rollback, docker started: exit 2"
t_grep '^systemctl start docker$' "$CALLS" "rollback, docker started: docker was started"
t_nogrep 'the target is as it was' "$OUT" "rollback, docker started: does not claim the target is as it was"
t_grep 'docker, started by this run, stays running' "$OUT" "rollback, docker started: says docker stays running"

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
t_eq "$RC" "1" "docker not installed: exit 1 (refused, nothing written)"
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
t_grep 'projects: done' "$OUT" "config-only project: done (its root/ member is a parent of the project, not a refusal)"
t_eq "$(fr_stat '%a' "$R/root")" "700" "config-only project: the existing /root keeps its mode (the archive's root/ is not restored over it)"

# --- the projects' location is found in the archive, not assumed ------------------------

new_env altroot
ARC="$(fx_archive "$E/a" --projects-root srv/hkb --project-volume p_data)"
rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "another backup root: exit 0"
t_file "$R/root/app/docker-compose.yml" "another backup root: the project is found and restored"
t_file "$R/$MP/data.txt" "another backup root: its volume too"
t_grep 'projects: done' "$OUT" "another backup root: done"
t_nofile "$R/srv" "another backup root: the nested archive itself is not restored"

new_env tworoots
ARC="$(fx_archive "$E/a" --projects-root srv/hkb --projects-root var/backups/hostkeeper --project-volume p_data)"
before="$(tree_state "$R")"
rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "two backup roots: exit 0"
t_grep 'refused: project archives in 2 places' "$OUT" "two backup roots: refused"
t_grep '^    /srv/hkb/$' "$OUT" "two backup roots: the first listed"
t_grep '^    /var/backups/hostkeeper/$' "$OUT" "two backup roots: the second listed"
t_grep 'projects: incomplete' "$OUT" "two backup roots: incomplete"
t_eq "$(tree_state "$R")" "$before" "two backup roots: nothing restored"
t_nogrep '^docker ' "$CALLS" "two backup roots: docker never called"

# --- a project's files are confined to its project directory ----------------------------

new_env confine
ARC="$(fx_archive "$E/a" --project-file root/other/evil.txt --project-file root/app/.ssh/config \
         --project-file root/app/keep.txt)"
rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "confined: exit 0"
t_grep 'refused: root/other/evil\.txt \(project app\): outside the project directory /root/app' "$OUT" \
  "confined: a member outside the project directory is refused"
t_nofile "$R/root/other" "confined: nothing written outside the project directory"
t_grep 'refused: root/app/\.ssh/config \(project app\): ' "$OUT" "confined: a file under .ssh in the project is refused"
t_nofile "$R/root/app/.ssh" "confined: nothing written under .ssh"
t_file "$R/root/app/keep.txt" "confined: the rest of the project is restored"
t_grep 'projects: incomplete: 2 path\(s\) in projects' "$OUT" "confined: incomplete, the refusals counted"

new_env etcproj
ARC="$(fx_archive "$E/a" --project-dir etc/app)"
rr "yes\n" "$ARC" projects
t_grep 'refused: etc/app/docker-compose\.yml \(project app\): under /etc' "$OUT" "project under /etc: refused"
t_nofile "$R/etc/app" "project under /etc: nothing written there"
t_grep 'projects: incomplete' "$OUT" "project under /etc: incomplete"

new_env nocompose
ARC="$(fx_archive "$E/a" --no-compose --project-volume p_data)"
before="$(tree_state "$R")"
rr "yes\n" "$ARC" projects
t_eq "$RC" "0" "no compose file: exit 0"
t_grep 'refused: project app: no compose file in its archive; not restored' "$OUT" "no compose file: the project is refused"
t_eq "$(tree_state "$R")" "$before" "no compose file: nothing restored, not even its volume"
t_nogrep '^docker volume' "$CALLS" "no compose file: no volume made"
t_grep 'projects: incomplete: 1 project\(s\)' "$OUT" "no compose file: incomplete"

# --- owners: project files by name (as the home phase), volume data by number -----------

new_env owners --accounts
ARC="$(fx_archive "$E/a" --project-volume p_data --project-owned-file root/app/byname.txt root:4242 \
         --project-owned-file root/app/ghost.txt ghostowner:4321)"
rr "yes\n" "$ARC" projects
t_eq "$(fr_stat '%u:%g' "$R/root/app/byname.txt")" "0:0" \
  "owners: a project file gets its header's owner NAME (root), not its number (4242)"
t_eq "$(fr_stat '%u:%g' "$R/$MP/db.dat")" "999:999" "owners: volume data keeps its numbers"
t_grep 'refused: root/app/ghost\.txt \(project app\): its owner \(ghostowner\) is not on this host' "$OUT" \
  "owners: a member whose owner name this host lacks is refused"
t_nofile "$R/root/app/ghost.txt" "owners: and not written"
t_grep 'projects: incomplete: 1 path\(s\) in projects' "$OUT" "owners: incomplete"

# --- a project file the host archive also holds is left to home/root ---------------------

# A healthy host: /root/app/docker-compose.yml is in the host archive (the
# root phase restores it, newer) and in the project's own, older archive.
# projects must not put the older copy over it.
new_env leftroot
mkdir -p "$E/ov/root/app"
printf 'services: {} # newer, from the host archive\n' > "$E/ov/root/app/docker-compose.yml"
ARC="$(fx_archive "$E/a" --project-volume p_data --overlay "$E/ov")"
rr "" "$ARC" projects
t_nogrep 'root/app/docker-compose\.yml$' <(grep -E '^  [<>ch.*][^ ]* ' "$OUT") \
  "left to root: the preview lists no change for the compose file"
t_grep '^  left to the root phase: /root/app/docker-compose\.yml \(project app\)$' "$OUT" "left to root: listed as left to the root phase"
t_grep '^  >f\+{9} root/app/conf/app\.conf$' "$OUT" "left to root: a project file the host archive lacks is still restored"
t_nogrep 'no compose file restored' "$OUT" "left to root: no missing-compose warning"
t_nogrep 'incomplete' "$OUT" "left to root: not counted as refused"
rr "yes\nyes\n" "$ARC" root projects
t_eq "$RC" "0" "left to root: root then projects, exit 0"
t_eq "$(head -1 "$R/root/app/docker-compose.yml" 2>/dev/null)" "services: {} # newer, from the host archive" \
  "left to root: the host archive's copy stays"
t_grep 'projects: check ok' "$OUT" "left to root: projects check ok"

# ============================== services ======================================

# From here on every target has the operator's account (alice, whose login
# keys fx_root puts in place), and every run comes as alice (SUDO_USER) from
# CLIENT (--client-addr): what the ssh gate's access check needs before ssh
# may be restarted. The address is built at run time (no literal here).
CLIENT="$(printf '2001:db8::%d' 7)"
export SUDO_USER=alice
RR_ARGS=(--client-addr "$CLIENT")
new_env() {
  local name=$1; shift
  E="$T_TMP/$name"
  R="$E/root"
  B="$E/broot"
  fx_root "$R" --accounts "$@"
  mkdir -p "$R/$VOLS"
  touch -d "$FX_MTIME" "$R/var/lib/docker/volumes" "$R/var/lib/docker" "$R/var/lib" "$R/var"
}

# rules <ports...>: the host's restored ufw rules, allowing each port, for
# IPv4 (user.rules) and IPv6 (user6.rules, whose chains ufw names ufw6-*).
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
  sed 's/ufw-user-/ufw6-user-/g' "$R/etc/ufw/user.rules" > "$R/etc/ufw/user6.rules"
}

# --- rules allow the ssh port: ufw restarted; compose-up printed, never run ----------

new_env svc-allow
rules 2222
ARC="$(fx_archive "$E/a")"
STUB_SS_PORTS=2222 STUB_SSHD_PORT=2222 STUB_SYSTEMCTL_DISABLED=ufw rr "yes\nok\n" "$ARC" services
t_eq "$RC" "0" "services, port allowed: exit 0"
t_grep '^systemctl restart ufw$' "$CALLS" "services, port allowed: systemctl restart ufw"
t_grep '^systemctl enable ufw$' "$CALLS" "services, port allowed: ufw enabled"
t_nogrep 'warn: ufw' "$OUT" "services, port allowed: no ufw warning"
t_grep '^next: sudo <REMOTE_MAINT_PATH> compose-up app confirm$' "$OUT" \
  "services: prints compose-up for the project (placeholder wrapper path)"
t_nogrep 'compose' "$CALLS" "services: compose is never run"
t_grep 'services: done' "$OUT" "services, port allowed: done"

STUB_SS_PORTS=2222 STUB_SSHD_PORT=2222 rr "yes\n" "$ARC" services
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

# raw_rules <line>...: user.rules holding exactly these rule lines, and
# user6.rules the same with ufw's IPv6 chain names.
raw_rules() {
  mkdir -p "$R/etc/ufw"
  { echo "*filter"; printf '%s\n' "$@"; echo "COMMIT"; } > "$R/etc/ufw/user.rules"
  sed 's/ufw-user-/ufw6-user-/g' "$R/etc/ufw/user.rules" > "$R/etc/ufw/user6.rules"
}
# An address built at run time, so no address literal sits in this file.
ADDR="$(printf '%d.%d.%d.%d' 198 51 100 7)"
# Rules that accept the port only on some path (to one address, on one
# interface, from one source), or after any rule that drops or rejects it
# (for everyone or only for some), do not count: the restart must fail closed.
for case in "to-addr|-A ufw-user-input -p tcp -d $ADDR --dport 22 -j ACCEPT" \
            "in-iface|-A ufw-user-input -i eth0 -p tcp --dport 22 -j ACCEPT" \
            "from-src|-A ufw-user-input -p tcp -s $ADDR --dport 22 -j ACCEPT" \
            "drop-first|-A ufw-user-input -p tcp --dport 22 -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "source-drop|-A ufw-user-input -p tcp -s $ADDR --dport 22 -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "iface-reject|-A ufw-user-input -i eth0 -p tcp --dport 22 -j REJECT|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "all-ports-drop|-A ufw-user-input -s $ADDR -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "sport-accept|-A ufw-user-input -p tcp --sport 22 -j ACCEPT" \
            "sports-accept|-A ufw-user-input -p tcp -m multiport --sports 22,53 -j ACCEPT" \
            "conntrack-accept|-A ufw-user-input -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" \
            "extra-match-accept|-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -j ACCEPT" \
            "negproto-drop|-A ufw-user-input ! -p udp -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "return-first|-A ufw-user-input -p tcp --dport 22 -j RETURN|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "unknown-target|-A ufw-user-input -p tcp --dport 22 -j hk-custom|-A ufw-user-input -p tcp --dport 22 -j ACCEPT"; do
  label="${case%%|*}"
  IFS='|' read -r -a lines <<< "${case#*|}"
  new_env "svc-$label"
  raw_rules "${lines[@]}"
  ARC="$(fx_archive "$E/a")"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  t_grep 'warn: ufw rules do not allow ssh port 22$' "$OUT" "services, $label rule: warning"
  t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, $label rule: ufw left alone"
  t_grep 'services: incomplete' "$OUT" "services, $label rule: incomplete"
done
# A dports list or range holding the port, ufw's limit rule (its rate-limit
# reject first, then the accept), and a drop for another protocol, do count.
for case in "dports|-A ufw-user-input -p tcp -m multiport --dports 80,22,443 -j ACCEPT" \
            "range|-A ufw-user-input -p tcp -m multiport --dports 20:30 -j ACCEPT" \
            "limit|-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -m recent --set|-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -m recent --update --seconds 30 --hitcount 6 -j ufw-user-limit|-A ufw-user-input -p tcp --dport 22 -j ufw-user-limit-accept" \
            "udp-drop|-A ufw-user-input -p udp --dport 22 -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "other-port-drop|-A ufw-user-input -p tcp --dport 2222 -j DROP|-A ufw-user-input -p tcp --dport 22 -j ACCEPT" \
            "app-profile|-A ufw-user-input -p tcp --dport 22 -j ACCEPT -m comment --comment 'dapp_OpenSSH'"; do
  label="${case%%|*}"
  IFS='|' read -r -a lines <<< "${case#*|}"
  new_env "svc-$label"
  raw_rules "${lines[@]}"
  ARC="$(fx_archive "$E/a")"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  t_grep '^systemctl restart ufw$' "$CALLS" "services, $label rule: ufw restarted"
done

# --- IPv6: with IPV6=yes (ufw's default) user6.rules must admit the port too ----------

for case in "v6-none|yes|-A ufw6-user-input -p tcp --dport 80 -j ACCEPT" \
            "v6-drop|yes|-A ufw6-user-input -p tcp -s ::1 --dport 22 -j DROP|-A ufw6-user-input -p tcp --dport 22 -j ACCEPT" \
            "v6-missing|yes|" \
            "v6-nodefault||"; do
  IFS='|' read -r label v6 rest <<< "$case"
  new_env "svc-$label"
  rules 22
  IFS='|' read -r -a lines <<< "$rest"
  if [[ -n "$rest" ]]; then
    { echo "*filter"; printf '%s\n' "${lines[@]}"; echo "COMMIT"; } > "$R/etc/ufw/user6.rules"
  else
    rm -f "$R/etc/ufw/user6.rules"
  fi
  mkdir -p "$R/etc/default"
  if [[ -n "$v6" ]]; then printf 'IPV6=%s\n' "$v6" > "$R/etc/default/ufw"; fi
  ARC="$(fx_archive "$E/a")"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  t_grep 'warn: ufw IPv6 rules do not allow ssh port 22$' "$OUT" "services, $label: IPv6 warning"
  t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, $label: ufw left alone"
  t_grep 'services: incomplete' "$OUT" "services, $label: incomplete"
done
# Real ufw writes no IPv6 rule for `ufw limit` ("Skipping unsupported IPv6
# 'limit' rule"; seen in the container test): user.rules has the limit rule,
# user6.rules nothing for the port. Still refused, but the warning says why
# and names the two ways out.
new_env svc-v6-limit
raw_rules "-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -m recent --set" \
  "-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -m recent --update --seconds 30 --hitcount 6 -j ufw-user-limit" \
  "-A ufw-user-input -p tcp --dport 22 -j ufw-user-limit-accept"
{ echo "*filter"; echo "-A ufw6-user-input -p tcp --dport 80 -j ACCEPT"; echo "COMMIT"; } > "$R/etc/ufw/user6.rules"
mkdir -p "$R/etc/default"
printf 'IPV6=yes\n' > "$R/etc/default/ufw"
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep 'warn: ufw IPv6 rules do not allow ssh port 22$' "$OUT" "services, v6 limit only: IPv6 warning"
t_grep 'port 22 is only rate-limited \(ufw limit\), and ufw writes no IPv6 rule for a limit' "$OUT" \
  "services, v6 limit only: says the limit rule has no IPv6 counterpart"
t_grep 'ufw allow from ::/0 to any port 22 proto tcp' "$OUT" "services, v6 limit only: names an IPv6 allow rule"
t_grep 'IPV6=no in /etc/default/ufw' "$OUT" "services, v6 limit only: names IPV6=no"
t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, v6 limit only: ufw left alone"
t_grep 'services: incomplete' "$OUT" "services, v6 limit only: incomplete"
# Without a limit rule the IPv6 warning stays as it was.
new_env svc-v6-plain
rules 22
{ echo "*filter"; echo "COMMIT"; } > "$R/etc/ufw/user6.rules"
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep 'warn: ufw IPv6 rules do not allow ssh port 22$' "$OUT" "services, v6 plain: IPv6 warning"
t_nogrep 'rate-limited' "$OUT" "services, v6 plain: no limit explanation"

new_env svc-v6-off
rules 22
rm -f "$R/etc/ufw/user6.rules"
mkdir -p "$R/etc/default"
printf 'IPV6=no\n' > "$R/etc/default/ufw"
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep '^systemctl restart ufw$' "$CALLS" "services, IPV6=no: user6.rules not needed, ufw restarted"

# rr_ufw_allows, sourced: none of these admits 2222, which no rule names as a
# destination port (the review's probe forms).
ufw_probe() {
  (
    source "$RUNNER"
    ROOT="$T_TMP/ufw-probe"
    mkdir -p "$ROOT/etc/ufw"
    { echo "*filter"; printf '%s\n' "$@"; echo "COMMIT"; } > "$ROOT/etc/ufw/user.rules"
    if rr_ufw_allows user.rules ufw 2222; then echo ALLOWS; else echo blocks; fi
  )
}
for case in "-A ufw-user-input -p tcp --sport 22 -j ACCEPT" \
            "-A ufw-user-input -p tcp -m multiport --sports 22,53 -j ACCEPT" \
            "-A ufw-user-input -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" \
            "-A ufw-user-input ! -p udp -j DROP|-A ufw-user-input -p tcp --dport 2222 -j ACCEPT" \
            "-A ufw-user-input -p tcp --dport 2222 -j RETURN|-A ufw-user-input -p tcp --dport 2222 -j ACCEPT" \
            "-A ufw-user-input -j hk-custom|-A ufw-user-input -p tcp --dport 2222 -j ACCEPT"; do
  IFS='|' read -r -a lines <<< "$case"
  t_eq "$(ufw_probe "${lines[@]}")" "blocks" "rr_ufw_allows 2222: ${lines[0]}"
done
t_eq "$(ufw_probe "-A ufw-user-input -p tcp --dport 2222 -j ACCEPT")" "ALLOWS" "rr_ufw_allows 2222: a plain accept for 2222 allows"

# ufw_check <port> <before.rules line, or ""> <user.rules line>...: rr_ufw_allows
# on these rules, sourced.
ufw_check() {
  local port=$1 before=$2
  shift 2
  (
    source "$RUNNER"
    ROOT="$T_TMP/ufw-check"
    rm -rf "$ROOT"
    mkdir -p "$ROOT/etc/ufw"
    { echo "*filter"; printf '%s\n' "$@"; echo "COMMIT"; } > "$ROOT/etc/ufw/user.rules"
    if [[ -n "$before" ]]; then
      { echo "*filter"; echo "$before"; echo "COMMIT"; } > "$ROOT/etc/ufw/before.rules"
    fi
    if rr_ufw_allows user.rules ufw "$port"; then echo ALLOWS; else echo blocks; fi
  )
}
ACC22="-A ufw-user-input -p tcp --dport 22 -j ACCEPT"
# ufw's app-profile forms (ufw allow / limit OpenSSH) carry a comment match: inert.
for case in "app|-A ufw-user-input -p tcp --dport 22 -j ACCEPT -m comment --comment 'dapp_OpenSSH'" \
            "app-limit|-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -m recent --set -m comment --comment 'dapp_OpenSSH'|-A ufw-user-input -p tcp --dport 22 -m conntrack --ctstate NEW -m recent --update --seconds 30 --hitcount 6 -j ufw-user-limit -m comment --comment 'dapp_OpenSSH'|-A ufw-user-input -p tcp --dport 22 -j ufw-user-limit-accept -m comment --comment 'dapp_OpenSSH'" \
            "app-multiport|-A ufw-user-input -p tcp -m multiport --dports 22 -j ACCEPT -m comment --comment 'dapp_OpenSSH'" \
            "udp-num-drop|-A ufw-user-input -p 17 --dport 22 -j DROP|$ACC22"; do
  IFS='|' read -r -a lines <<< "${case#*|}"
  t_eq "$(ufw_check 22 "" "${lines[@]}")" "ALLOWS" "rr_ufw_allows 22, ${case%%|*}: allows"
done
for case in "goto|-A ufw-user-input -p tcp --dport 22 -g hk-chain|$ACC22" \
            "goto-long|-A ufw-user-input -p tcp --dport 22 --goto hk-chain|$ACC22" \
            "insert-after|$ACC22|-I ufw-user-input -p tcp --dport 22 -j DROP" \
            "insert-long|$ACC22|--insert ufw-user-input -s ::1 -p tcp --dport 22 -j REJECT" \
            "append-long|--append ufw-user-input -p tcp --dport 22 -j DROP|$ACC22" \
            "proto-6|-A ufw-user-input -p 6 --dport 22 -j DROP|$ACC22" \
            "proto-unknown|-A ufw-user-input -p hkproto --dport 22 -j DROP|$ACC22"; do
  IFS='|' read -r -a lines <<< "${case#*|}"
  t_eq "$(ufw_check 22 "" "${lines[@]}")" "blocks" "rr_ufw_allows 22, ${case%%|*}: blocks"
done
# before.rules: a drop for another protocol does not block; tcp by number,
# or a negated protocol, does.
t_eq "$(ufw_check 22 "-A ufw-before-input -p udp -m multiport --dports 20:30 -j DROP" "$ACC22")" "ALLOWS" \
  "rr_ufw_allows 22, before.rules udp drop over the port: allows"
t_eq "$(ufw_check 22 "-A ufw-before-input -p 6 --dport 22 -j DROP" "$ACC22")" "blocks" \
  "rr_ufw_allows 22, before.rules drop for proto 6: blocks"
t_eq "$(ufw_check 22 "-A ufw-before-input ! -p udp --dport 22 -j DROP" "$ACC22")" "blocks" \
  "rr_ufw_allows 22, before.rules negated-protocol drop: blocks"

# --- a drop for the ssh port in the restored before/after rules blocks too --------------

for case in "before|before.rules|-A ufw-before-input -p tcp --dport 22 -j DROP|warn: ufw rules do not allow ssh port 22$" \
            "after6|after6.rules|-A ufw6-after-input -p tcp -m multiport --dports 20:30 -j REJECT|warn: ufw IPv6 rules do not allow ssh port 22$"; do
  IFS='|' read -r label file line want <<< "$case"
  new_env "svc-$label"
  rules 22
  { echo "*filter"; echo "$line"; echo "COMMIT"; } > "$R/etc/ufw/$file"
  ARC="$(fx_archive "$E/a")"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  t_grep "$want" "$OUT" "services, a drop in $file: warning"
  t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, a drop in $file: ufw left alone"
done
new_env svc-before-other
rules 22
printf '%s\n' "*filter" "-A ufw-before-input -m conntrack --ctstate INVALID -j DROP" \
  "-A ufw-before-input -p tcp --dport 2222 -j DROP" "COMMIT" > "$R/etc/ufw/before.rules"
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep '^systemctl restart ufw$' "$CALLS" "services, before.rules drops that do not name the ssh port: ufw restarted"

# --- ssh is never restarted onto a port the loaded firewall drops ------------------------

# ufw active and fine as it is; its restored rules admit only 22; the restored
# sshd configuration (newer than sshd's start) moves sshd to 2222.
new_env svc-lock
rules 22
mkdir -p "$R/etc/ssh"
echo "Port 2222" > "$R/etc/ssh/sshd_config"
ARC="$(fx_archive "$E/a")"
STUB_SSHD_PORT=2222 STUB_SS_PORTS=22 STUB_SYSTEMCTL_SINCE="ssh=946684800" rr "yes\n" "$ARC" services
t_eq "$RC" "0" "lock-out: exit 0"
t_grep 'warn: ufw rules do not allow ssh port 2222$' "$OUT" "lock-out: the ufw warning"
t_grep 'warn: ssh left as it is: ufw is active' "$OUT" "lock-out: ssh is left alone, and says why"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "lock-out: ssh not restarted"
t_grep 'services: incomplete: ssh not restarted' "$OUT" "lock-out: incomplete"
# (a): ufw not active, and the phase does not start it (its gate failed): ssh may restart.
STUB_SYSTEMCTL_INACTIVE=ufw STUB_SSHD_PORT=2222 STUB_SS_PORTS=22 STUB_SYSTEMCTL_SINCE="ssh=946684800" \
  rr "yes\n" "$ARC" services
t_grep '^systemctl restart ssh$' "$CALLS" "lock-out, ufw not active: ssh restarted"
t_nogrep '^systemctl (restart|enable|start)[a-z -]* ufw' "$CALLS" "lock-out, ufw not active: ufw not started"
STUB_SYSTEMCTL_NOUNIT=ufw STUB_SSHD_PORT=2222 STUB_SS_PORTS=22 STUB_SYSTEMCTL_SINCE="ssh=946684800" \
  rr "yes\n" "$ARC" services
t_grep '^systemctl restart ssh$' "$CALLS" "lock-out, ufw not installed: ssh restarted"

# When the ports cannot be determined, the ssh refusal says that.
STUB_SS_FAIL=1 STUB_SYSTEMCTL_SINCE="ssh=946684800" rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: ufw is active and the ssh ports could not be determined' "$OUT" \
  "lock-out, ports unknown: the ssh refusal says why"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "lock-out, ports unknown: ssh not restarted"

# The firewall is checked again right before ssh: here sshd's listener moves
# to 2222 between the preview (ss calls 1 and 2) and the apply.
new_env svc-lock-late
rules 22
mkdir -p "$R/etc/ssh"
echo "Port 22" > "$R/etc/ssh/sshd_config"
ARC="$(fx_archive "$E/a")"
STUB_SS_LATER="3 2222" STUB_SYSTEMCTL_SINCE="ssh=946684800" rr "yes\n" "$ARC" services
t_grep 'service ssh: systemctl restart' "$OUT" "lock-out, late: the preview planned the restart"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "lock-out, late: ssh not restarted after all"
t_grep 'warn: ssh left as it is: ufw is active' "$OUT" "lock-out, late: says why"
t_grep 'services: incomplete: ssh not restarted' "$OUT" "lock-out, late: incomplete"

# --- the ports ufw must admit: those sshd listens on now AND the configured ones -------

new_env svc-listen
rules 2222
ARC="$(fx_archive "$E/a")"
STUB_SS_PORTS=22 STUB_SSHD_PORT=2222 STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep 'warn: ufw rules do not allow ssh port 22$' "$OUT" "services, listening on 22, configured 2222, rules 2222: warning"
t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, listening on 22, configured 2222, rules 2222: ufw left alone"
t_grep 'services: incomplete' "$OUT" "services, listening on 22, configured 2222, rules 2222: incomplete"

new_env svc-listen-both
rules 22 2222
ARC="$(fx_archive "$E/a")"
STUB_SS_PORTS=22 STUB_SSHD_PORT=2222 STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep '^systemctl restart ufw$' "$CALLS" "services, rules admit both 22 and 2222: ufw restarted"
t_nogrep 'warn: ufw' "$OUT" "services, rules admit both: no warning"

# A ListenAddress with a port overrides Port: that port must be admitted too.
new_env svc-laddr
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SSHD_LISTEN="[::]:2200" STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
t_grep 'warn: ufw rules do not allow ssh port 2200$' "$OUT" "services, ListenAddress port 2200 not admitted: warning"
t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, ListenAddress port not admitted: ufw left alone"

# When either set cannot be determined, ufw is not restarted.
for knob in STUB_SS_FAIL=1 STUB_SS_PORTS=none STUB_SSHD_TFAIL=1; do
  new_env "svc-unknown-${knob%%=*}"
  rules 22
  ARC="$(fx_archive "$E/a")"
  export "${knob?}"
  STUB_SYSTEMCTL_DISABLED=ufw rr "yes\n" "$ARC" services
  unset "${knob%%=*}"
  t_grep 'warn: could not tell which ports sshd' "$OUT" "services, $knob: warning"
  t_nogrep '^systemctl (restart|enable)[a-z -]* ufw' "$CALLS" "services, $knob: ufw left alone"
  t_grep 'services: incomplete' "$OUT" "services, $knob: incomplete"
done

# --- a unit is restarted when its restored configuration changed after it started -------

new_env svc-stale
rules 22
mkdir -p "$R/etc/fail2ban"
echo "[sshd]" > "$R/etc/fail2ban/jail.local"
ARC="$(fx_archive "$E/a")"
# 946684800 is 2000-01-01: fail2ban started before the file was written.
STUB_SYSTEMCTL_SINCE="fail2ban=946684800" rr "yes\n" "$ARC" services
t_grep 'service fail2ban: systemctl restart' "$OUT" "stale unit: the preview says restart"
t_grep '^systemctl restart fail2ban$' "$CALLS" "stale unit: restarted"
t_nogrep '^systemctl (restart|enable)[a-z -]* cron' "$CALLS" "stale unit: a unit whose config is older is left alone"
# The stub's default start time is after every file: the config is older.
rr "yes\n" "$ARC" services
t_grep 'services: already done' "$OUT" "unit started after its config changed: already done"
t_nogrep '^systemctl restart' "$CALLS" "unit started after its config changed: nothing restarted"

# --- the reminder prints whenever ssh or ufw was restarted, even if the check fails ------

new_env svc-remind
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ufw STUB_SYSTEMCTL_INACTIVE=fail2ban rr "yes\n" "$ARC" services
t_eq "$RC" "2" "reminder: the check fails (fail2ban stays down)"
t_grep '^systemctl restart ufw$' "$CALLS" "reminder: ufw was restarted"
t_grep 'Open a NEW login now' "$OUT" "hold: reached even though the check failed"
# ufw restarted, then the ssh restart fails: the apply fails, the reminder still prints.
mkdir -p "$R/etc/ssh"
echo "Port 22" > "$R/etc/ssh/sshd_config"
STUB_SYSTEMCTL_DISABLED=ufw STUB_SYSTEMCTL_SINCE="ssh=946684800" STUB_SYSTEMCTL_FAIL="restart ssh" \
  rr "yes\n" "$ARC" services
t_eq "$RC" "2" "reminder: the ssh restart fails"
t_grep '^systemctl restart ufw$' "$CALLS" "reminder, failed apply: ufw was restarted"
t_grep 'Open a NEW login now' "$OUT" "hold: reached even though the apply failed"

# --- ssh: sshd -t must pass before it is started; second-session reminder -------------

new_env svc-ssh-bad
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ssh STUB_SSHD_POST_RC=1 rr "yes\n" "$ARC" services
t_eq "$RC" "0" "services, sshd -t fails: exit 0 (ssh skipped, the rest applied)"
t_grep 'warn: ssh left as it is: sshd -t FAILED' "$OUT" "services, sshd -t fails: says why"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "services, sshd -t fails: ssh not enabled, started or restarted"
t_grep 'services: incomplete: ssh not restarted' "$OUT" "services, sshd -t fails: incomplete"

# A ListenAddress this host does not have: sshd would not bind it.
new_env svc-ssh-addr
rules 22
mkdir -p "$R/etc/ssh"
echo "Port 22" > "$R/etc/ssh/sshd_config"
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_SINCE="ssh=946684800" STUB_SSHD_LISTEN="$ADDR:22 [::]:22" rr "yes\n" "$ARC" services
t_eq "$RC" "0" "services, non-local ListenAddress: exit 0"
t_grep 'warn: ssh left as it is: ListenAddress .* is not an address of this host' "$OUT" "services, non-local ListenAddress: warning"
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "services, non-local ListenAddress: ssh not restarted"
t_grep 'services: incomplete: ssh not restarted' "$OUT" "services, non-local ListenAddress: incomplete"
STUB_IP_ADDRS="$ADDR" STUB_SYSTEMCTL_SINCE="ssh=946684800" STUB_SSHD_LISTEN="$ADDR:22 [::]:22" rr "yes\nok\n" "$ARC" services
t_grep '^systemctl restart ssh$' "$CALLS" "services, ListenAddress local and config newer than sshd: ssh restarted"
t_grep 'Open a NEW login now' "$OUT" "services, ssh restarted: the hold asks for a new login"
t_eq "$(grep -m1 -E '^(systemctl restart ssh|ip )' "$CALLS" | cut -d' ' -f1)" "ip" \
  "services, ssh restarted: an address check precedes the restart"
t_eq "$(grep -c '^ip ' "$CALLS")" "2" "services, ssh restarted: the address check runs in the preview and again before the restart"
t_eq "$(grep -c '^sshd -t$' "$CALLS")" "2" "services, ssh restarted: sshd -t runs in the preview and again before the restart"
STUB_SYSTEMCTL_SINCE="ssh=946684800" STUB_IP_FAIL=1 rr "yes\n" "$ARC" services
t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "services, ip fails: ssh not restarted"

new_env svc-ssh
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_DISABLED=ssh rr "yes\nok\n" "$ARC" services
t_eq "$RC" "0" "services, ssh: exit 0"
t_grep '^sshd -t$' "$CALLS" "services, ssh: sshd -t checked"
t_grep '^systemctl enable --now ssh$' "$CALLS" "services, ssh: enabled and started"
t_grep 'ssh -o ControlMaster=no -o ControlPath=none <your ssh alias>' "$OUT" "services, ssh: the hold names a non-multiplexed login"
t_grep 'services: new login confirmed' "$OUT" "services, ssh: ok confirms the login"
t_grep 'services: done' "$OUT" "services, ssh: done"

# --- ssh: the operator must still be able to log in under the restored config ---------

SINCE="ssh=946684800"   # sshd started in 2000: its restored configuration is newer
# ssh_env <name>: a target whose ssh needs a restart, ufw admitting port 22.
ssh_env() {
  new_env "$1"
  rules 22
  mkdir -p "$R/etc/ssh"
  echo "Port 22" > "$R/etc/ssh/sshd_config"
  ARC="$(fx_archive "$E/a")"
}
# no_ssh_restart <label>: ssh left alone, and the phase incomplete.
no_ssh_restart() {
  t_nogrep '^systemctl (enable|restart|start)[a-z -]* ssh$' "$CALLS" "$1: ssh not restarted"
  t_grep 'services: incomplete: .*ssh not restarted' "$OUT" "$1: incomplete"
}
# ssh_restarted <label>
ssh_restarted() { t_grep '^systemctl restart ssh$' "$CALLS" "$1: ssh restarted"; }

ssh_env acc-ok
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
ssh_restarted "access, admitted"
t_grep "^sshd -T -C user=alice,host=$CLIENT,addr=$CLIENT\$" "$CALLS" \
  "access: sshd -T -C evaluates the operator's login from the client address"

# AllowGroups naming a group alice is not in (accounts skips groups this host
# lacks, so this is how a restore locks the operator out).
ssh_env acc-allowgroups
echo "allowgroups sshlogin" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: allowgroups does not admit alice' "$OUT" "access, AllowGroups without her group: says why"
no_ssh_restart "access, AllowGroups without her group"
echo "allowgroups sshlogin alice" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
ssh_restarted "access, AllowGroups naming her primary group"
printf 'sshlogin:x:1500:zed,alice\n' >> "$R/etc/group"
echo "allowgroups sshlogin" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
ssh_restarted "access, AllowGroups naming a group that lists her"
echo "denygroups sshl*" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: denygroups refuses alice' "$OUT" "access, DenyGroups matching one of her groups: says why"
no_ssh_restart "access, DenyGroups matching one of her groups"

ssh_env acc-users
echo "denyusers alice" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: denyusers refuses alice' "$OUT" "access, DenyUsers names her: says why"
no_ssh_restart "access, DenyUsers names her"
printf 'allowusers bob\nallowusers al*\n' > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
ssh_restarted "access, AllowUsers glob admits her"
echo "allowusers alice@*" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep "warn: ssh left as it is: allowusers entry 'alice@\\*' cannot be checked here" "$OUT" \
  "access, a user@host pattern: fails closed"
no_ssh_restart "access, a user@host pattern"
echo "allowusers [a]lice" > "$E/extra"
STUB_SSHD_EXTRA="$E/extra" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
no_ssh_restart "access, a character class (sshd has none)"

ssh_env acc-pubkey
STUB_SSHD_PUBKEY=no STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: it would not accept a key login' "$OUT" "access, pubkeyauthentication no: says why"
no_ssh_restart "access, pubkeyauthentication no"

# The keys file: resolved for her, it must exist and hold a key line.
ssh_env acc-keys
STUB_SSHD_AKF=".ssh/none_here" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: no AuthorizedKeysFile it names for alice holds a key here' "$OUT" \
  "access, keys file missing: says why"
no_ssh_restart "access, keys file missing"
STUB_SSHD_AKF="/etc/ssh/keys/%u" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
no_ssh_restart "access, an absolute keys path that is not there"
STUB_SSHD_AKF="%h/.ssh/authorized_keys" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
ssh_restarted "access, %h expanded to her home"
STUB_SSHD_AKF="/home/%u/.ssh/%k" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
no_ssh_restart "access, an unknown % token"
printf '# only a comment\n' > "$R/home/alice/.ssh/authorized_keys"
: > "$R/home/alice/.ssh/authorized_keys2"
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
no_ssh_restart "access, keys files without a key line"

# A Match block that changes AllowUsers for the client's address: what
# sshd -T -C reports for that address decides.
ssh_env acc-match
echo "allowusers bob" > "$E/match"
STUB_SSHD_MATCH_ADDR="$CLIENT" STUB_SSHD_MATCH_FILE="$E/match" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: allowusers does not admit alice' "$OUT" "access, Match for her address: evaluated through -C"
no_ssh_restart "access, Match for her address"
STUB_SSHD_MATCH_ADDR="$(printf '2001:db8::%d' 99)" STUB_SSHD_MATCH_FILE="$E/match" STUB_SYSTEMCTL_SINCE=$SINCE \
  rr "yes\nok\n" "$ARC" services
ssh_restarted "access, Match for another address"

# What cannot be evaluated fails closed.
ssh_env acc-unknown
RR_ARGS=(--client-addr "")
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
RR_ARGS=(--client-addr "$CLIENT")
t_grep 'warn: ssh left as it is: no client address' "$OUT" "access, no client address: says why"
no_ssh_restart "access, no client address"
SUDO_USER="" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: cannot tell which account you log in as' "$OUT" "access, no SUDO_USER: says why"
no_ssh_restart "access, no SUDO_USER"
STUB_SSHD_CFAIL=1 STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'warn: ssh left as it is: could not read its configuration for your login' "$OUT" "access, sshd -T -C fails: says why"
no_ssh_restart "access, sshd -T -C fails"
RR_ARGS=(--client-addr 'x;y')
rr "yes\n" "$ARC" services
RR_ARGS=(--client-addr "$CLIENT")
t_eq "$RC" "1" "a --client-addr that is not an address: refused (exit 1)"
t_grep 'is not an IP address' "$OUT" "a --client-addr that is not an address: says why"

# --- the hold: a new login proven, or /etc/ssh put back ---------------------------------

# etc restores /etc/ssh (and ufw rules that admit 22); services then restarts ssh.
new_env hold --etc
rules 22
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "hold: etc applied"
t_grep 'archive' "$R/etc/ssh/sshd_config" "hold: etc restored sshd_config"
PRE="$(ls -d "$B"/pre-restore/*/ | tail -1)"
t_eq "$(cat "$PRE/archive" 2>/dev/null)" "$FX_NAME" "hold: the run records which archive it restores"
t_eq "$(fr_stat '%a' "$PRE/archive" 2>/dev/null)" "600" "hold: that record is root-only (0600)"
ssh1="$(tree_state "$R/etc/ssh")"
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_eq "$RC" "0" "hold, no ok: exit 0 (the run goes on)"
t_grep 'restore run finished' "$OUT" "hold, no ok: the run reaches its normal end"
t_grep 'services: no ok; putting ssh back' "$OUT" "hold, no ok: says it puts ssh back"
t_grep '^  put back: etc/ssh/sshd_config$' "$OUT" "hold, no ok: sshd_config put back"
t_grep '^  removed: etc/ssh/sshd_config\.d/x\.conf \(the restore created it\)$' "$OUT" "hold, no ok: a file the restore created is removed"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "hold, no ok: /etc/ssh identical to before the restore"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "2" "hold, no ok: ssh restarted again, on the pre-restore config"
t_eq "$(grep -E '^(sshd -t|systemctl restart ssh)$' "$CALLS" | tail -2 | tr '\n' ,)" "sshd -t,systemctl restart ssh," \
  "hold, no ok: sshd -t passes before that restart"
t_grep 'services: incomplete: .*new login not confirmed, ssh put back' "$OUT" "hold, no ok: incomplete"
t_nogrep "$FX_SENTINEL" "$OUT" "hold, no ok: no file contents"
t_nogrep 'ufw disable' "$OUT" "hold, no ok: ufw was not restarted, so no ufw line"
# etc put the archive's host keys in place; the revert puts the fresh ones back.
t_grep 'host keys are back to the fresh host' "$OUT" "hold, no ok: says the host keys are the fresh host's again"
# ufw restarted as well: putting ssh back does not touch it, and says so.
STUB_SYSTEMCTL_DISABLED=ufw STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_grep '^systemctl restart ufw$' "$CALLS" "hold, no ok, ufw too: ufw was restarted"
t_grep 'services: /etc/ssh is as it was before the restore' "$OUT" "hold, no ok, ufw too: ssh put back"
t_grep 'ufw disable' "$OUT" "hold, no ok, ufw too: says how to turn ufw off"

# The same, answered ok: the restored configuration stays.
new_env hold-ok --etc
rules 22
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
ssh1="$(tree_state "$R/etc/ssh")"
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
t_grep 'services: new login confirmed' "$OUT" "hold, ok: confirmed"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh1" "hold, ok: /etc/ssh stays restored"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "1" "hold, ok: ssh restarted once"
t_nogrep 'putting ssh back' "$OUT" "hold, ok: nothing put back"

# No etc phase ever changed /etc/ssh: nothing to put back; the steps instead.
ssh_env hold-nocopy
STUB_SYSTEMCTL_DISABLED=ufw STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\n" "$ARC" services
t_grep 'no pre-restore copy of /etc/ssh was found' "$OUT" "hold, no copy: says so"
t_grep 'sshd -T -C user=<you>' "$OUT" "hold, no copy: prints the recovery steps"
t_grep 'ufw disable' "$OUT" "hold, no copy: ufw was restarted, so its recovery line too"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "1" "hold, no copy: ssh not restarted again"
t_grep 'services: incomplete: .*new login not confirmed, ssh NOT put back' "$OUT" "hold, no copy: incomplete"

# Only ufw was restarted (ssh needed no restart): a no puts nothing of ssh
# back, even though etc did change /etc/ssh; the ufw recovery instead.
new_env hold-ufw-only --etc
rules 22
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
ssh1="$(tree_state "$R/etc/ssh")"
STUB_SYSTEMCTL_DISABLED=ufw rr "yes\nno\n" "$ARC" services
t_eq "$RC" "0" "hold, ufw only: exit 0"
t_grep '^systemctl restart ufw$' "$CALLS" "hold, ufw only: ufw was restarted"
t_nogrep 'puts ssh back' "$OUT" "hold, ufw only: the prompt does not promise to put ssh back"
t_nogrep 'put back' "$OUT" "hold, ufw only: nothing of ssh put back"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "0" "hold, ufw only: ssh not restarted"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh1" "hold, ufw only: /etc/ssh left as etc restored it"
t_grep 'ufw disable' "$OUT" "hold, ufw only: says how to turn ufw off"
t_grep 'services: incomplete: .*new login not confirmed' "$OUT" "hold, ufw only: incomplete"

# An older run, for another archive (and one from before runs recorded
# theirs), holds another /etc/ssh: the revert takes only this archive's record.
new_env hold-other-archive --etc
rules 22
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
for old in "20000101-000000-1 19990101-000000.tar.gz" "20000101-000001-2 -"; do
  d="$B/pre-restore/${old% *}"
  mkdir -p "$d/etc/etc/ssh"
  : > "$d/etc.log"
  echo "Port 2200 # an older restore" > "$d/etc/etc/ssh/sshd_config"
  if [[ "${old#* }" != - ]]; then echo "${old#* }" > "$d/archive"; fi
done
rr "yes\n" "$ARC" etc
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_grep '^  put back: etc/ssh/sshd_config$' "$OUT" "hold, other archive: sshd_config put back"
t_nogrep 'older restore' "$R/etc/ssh/sshd_config" "hold, other archive: not from an older restore's record"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "hold, other archive: /etc/ssh as before THIS restore"
# No record for this archive at all: the steps, naming it.
for d in "$B"/pre-restore/*/; do
  if [[ "$(cat "$d/archive" 2>/dev/null)" == "$FX_NAME" ]]; then rm -rf "$d"; fi
done
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_eq "$(grep -c '^  put back' "$OUT")" "0" "hold, other archive: nothing taken from another archive's record"
t_grep "no pre-restore copy of /etc/ssh was found.*$FX_NAME" "$OUT" "hold, no record for this archive: says so, naming it"
t_grep 'services: incomplete: .*ssh NOT put back' "$OUT" "hold, no record for this archive: incomplete"

# The pre-restore configuration listens on a port the running ufw rules drop:
# ssh is not restarted on it.
new_env hold-fw-block --etc
rules 22
echo "Port 2222" >> "$R/etc/ssh/sshd_config"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
ssh1="$(tree_state "$R/etc/ssh")"
STUB_SSHD_PORT_WHEN="# fresh 2222" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_eq "$RC" "0" "hold, firewall blocks the old port: exit 0"
t_grep '^  put back: etc/ssh/sshd_config$' "$OUT" "hold, firewall blocks the old port: files put back first"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "1" "hold, firewall blocks the old port: ssh not restarted again"
t_grep 'ufw is active and its rules do not admit port 2222' "$OUT" "hold, firewall blocks the old port: says why, naming the port"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh1" "hold, firewall blocks the old port: /etc/ssh back as sshd runs it (restored)"
t_grep '/etc/ssh left as it runs now \(the restored configuration\)' "$OUT" "hold, firewall blocks the old port: says so"
t_grep 'stays in effect across a reboot' "$OUT" "hold, firewall blocks the old port: warns about a reboot"
t_nogrep 'host keys are back' "$OUT" "hold, firewall blocks the old port: no host-key line (the keys stay)"
t_grep 'sshd -T -C user=<you>' "$OUT" "hold, firewall blocks the old port: the recovery steps"
t_nogrep '^     - then: sshd -t && systemctl restart ssh$' "$OUT" "hold, firewall blocks the old port: no bare restart line"
t_grep 'only after admitting port 2222 in ufw' "$OUT" "hold, firewall blocks the old port: the restart line qualified"
t_nogrep '\(above\)' "$OUT" "hold, firewall blocks the old port: no pointer to hidden output"
t_grep 'services: incomplete: .*ssh NOT put back \(firewall does not admit port 2222\)' "$OUT" \
  "hold, firewall blocks the old port: incomplete, with why"

# The pre-restore configuration fails sshd -t: the same, /etc/ssh back as it runs.
new_env hold-sshd-t --etc
rules 22
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
ssh1="$(tree_state "$R/etc/ssh")"
STUB_SSHD_T_FAIL_WHEN="# fresh" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_eq "$RC" "0" "hold, pre-restore config fails sshd -t: exit 0"
t_grep 'sshd -t FAILED on the pre-restore configuration' "$OUT" "hold, pre-restore config fails sshd -t: says so"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "1" "hold, pre-restore config fails sshd -t: ssh not restarted again"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh1" "hold, pre-restore config fails sshd -t: /etc/ssh back as sshd runs it"
t_grep '/etc/ssh left as it runs now' "$OUT" "hold, pre-restore config fails sshd -t: says so"
t_grep 'services: incomplete: .*ssh NOT put back \(pre-restore config fails sshd -t\)' "$OUT" \
  "hold, pre-restore config fails sshd -t: incomplete, with why"

# The steps' ssh restart failed (sshd down, not listening), ufw active: the
# revert starts it on the pre-restore configuration, without asking the
# firewall (a stopped sshd can only gain).
new_env hold-ssh-down --etc
rules 22
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
STUB_SYSTEMCTL_FAIL_ONCE="restart ssh" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_eq "$RC" "2" "hold, sshd down: the steps failed (exit 2)"
t_grep 'services: systemctl restart ssh FAILED' "$OUT" "hold, sshd down: the steps' restart failed"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "2" "hold, sshd down: the revert restarts ssh"
t_grep 'services: ssh restarted on its pre-restore configuration' "$OUT" "hold, sshd down: ssh back up"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "hold, sshd down: /etc/ssh identical to before the restore"
t_nogrep '\(above\)' "$OUT" "hold, sshd down: no pointer to hidden output"
t_grep 'ssh is not running, so it is started on the pre-restore configuration' "$OUT" "hold, sshd down: says it skips the firewall check, as sshd is down"

# sshd down and the pre-restore configuration failing sshd -t: the files go
# back as the restore wrote them, without claiming sshd runs them.
new_env hold-ssh-down-t --etc
rules 22
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
STUB_SSHD_T_FAIL_WHEN="# fresh" STUB_SYSTEMCTL_FAIL_ONCE="restart ssh" STUB_SYSTEMCTL_SINCE=$SINCE \
  rr "yes\nno\n" "$ARC" services
t_grep 'sshd -t FAILED on the pre-restore configuration' "$OUT" "hold, sshd down, sshd -t fails: says so"
t_nogrep 'as it runs now' "$OUT" "hold, sshd down, sshd -t fails: no claim that sshd runs the files"
t_grep 'left as the restore wrote it .*sshd is not' "$OUT" "hold, sshd down, sshd -t fails: says sshd is not running"

# sshd running but its listener not seen at the revert (ss shows none from
# then on): the firewall check reads the configured ports only, so ssh is
# still restarted. The first run counts the ss calls up to the hold.
new_env hold-nolisten --etc
rules 22
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
n_ss="$(grep -c '^ss ' "$CALLS")"
new_env hold-nolisten2 --etc
rules 22
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
STUB_SS_LATER="$((n_ss + 1)) none" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nno\n" "$ARC" services
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "2" "hold, no listener seen at the revert: ssh restarted (configured ports checked)"
t_grep 'services: ssh restarted on its pre-restore configuration' "$OUT" "hold, no listener seen at the revert: ssh put back"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "hold, no listener seen at the revert: /etc/ssh identical to before the restore"

# After the hold, ok or not, the run's own signal handling is back
# (rr_stage's: an interrupt ends the run with 130, a hangup 129, a TERM 143).
for ans in ok no; do
  got="$(
    export PATH="$BIN:$PATH"
    source "$RUNNER"
    RR_SVC_DID=(ufw)
    rr_hold_traps
    rr_services_hold <<< "$ans" > /dev/null 2>&1
    trap -p INT HUP TERM
  )"
  t_eq "$got" "trap -- 'rr_interrupted' SIGINT
trap -- 'exit 129' SIGHUP
trap -- 'exit 143' SIGTERM" "after the hold ($ans): the run's traps are back"
done

# hold_bg <name>: an env whose etc phase restored /etc/ssh (ssh0 is its tree
# before), then services started in the background as its own job (set -m:
# without job control bash would start it with INT ignored, which no trap can
# undo), its terminal a fifo (fd 3 the writer), waited for until it reaches
# the hold. Sets HOLD_BG.
hold_bg() {
  local name=$1
  new_env "$name" --etc
  rules 22
  ssh0="$(tree_state "$R/etc/ssh")"
  ARC="$(fx_archive "$E/a" --etc)"
  rr "yes\n" "$ARC" etc
  ARC="$B/host/$FX_NAME"
  mkfifo "$E/fifo"
  exec 3<> "$E/fifo"
  printf 'yes\n' >&3
  set -m
  STUB_SYSTEMCTL_SINCE=$SINCE ROOT="$R" PATH="$BIN:$PATH" fakeroot -i "$E/fakeroot.state" -s "$E/fakeroot.state" -- \
    bash -c 'echo $$ > "$0"; exec bash "$@"' "$E/pid" \
    "$RUNNER" --root "$R" --backup-root "$B" "${RR_ARGS[@]}" "$ARC" services < "$E/fifo" > "$E/out" 2>&1 3>&- &
  HOLD_BG=$!
  set +m
  for _ in $(seq 1 100); do grep -q 'type ok once' "$E/out" 2>/dev/null && break; sleep 0.1; done
  t_grep 'type ok once' "$E/out" "$name: the runner reached the hold"
}

# hold_bg_wait: wait (bounded: the hold notices a signal within one 2-second
# slice) for the background run, then kill it if it is still there. Sets RC.
hold_bg_wait() {
  for _ in $(seq 1 100); do kill -0 "$HOLD_BG" 2>/dev/null || break; sleep 0.1; done
  kill -KILL "$(cat "$E/pid")" 2>/dev/null
  wait "$HOLD_BG"; RC=$?
}

# The session hangs up during the hold (the lockout itself, most likely):
# caught, and ssh is put back all the same, with the rest of the run's output
# in a root-only log as the terminal is gone. hup_test <name> <close>: send
# the hangup; with <close> 1 the terminal then ends (the writer closes), with
# 0 it never reports an end (sudo's own pty need not), so only the hold's
# timed reads notice the hangup.
hup_test() {
  local name=$1 close=$2 log
  hold_bg "$name"
  kill -HUP "$(cat "$E/pid")" 2>/dev/null
  if [[ $close == 1 ]]; then sleep 0.2; exec 3>&-; fi
  hold_bg_wait
  if [[ $close == 0 ]]; then exec 3>&-; fi
  log="$(ls "$B"/pre-restore/*/hold.log 2>/dev/null | tail -1)"
  cat "$E/out" ${log:+"$log"} >> "$ALL"
  t_eq "$RC" "0" "$name: the run goes on to its end (exit 0, not 129 or killed)"
  t_grep 'hung up during the hold; putting ssh back' "${log:-/dev/null}" "$name: caught, ssh put back (in hold.log)"
  t_grep 'restore run finished' "${log:-/dev/null}" "$name: the rest of the run is in hold.log"
  t_eq "$(fr_stat '%a' "$log" 2>/dev/null)" "600" "$name: hold.log is root-only (0600)"
  t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "$name: /etc/ssh identical to before the restore"
}
hup_test hold-hup 1
hup_test hold-hup-open 0

# Ctrl-C (or a TERM) during the hold, the terminal still there: "not ok", ssh
# put back, the output still on the terminal. sig_test <name> <signal>.
sig_test() {
  local name=$1 sig=$2
  hold_bg "$name"
  kill -s "$sig" "$(cat "$E/pid")" 2>/dev/null
  hold_bg_wait
  exec 3>&-
  cat "$E/out" >> "$ALL"
  t_eq "$RC" "0" "$name: the run goes on to its end (exit 0, not killed by $sig)"
  t_grep "interrupted \\($sig\\) during the hold; putting ssh back" "$E/out" "$name: caught, says so on the terminal"
  t_grep 'services: ssh restarted on its pre-restore configuration' "$E/out" "$name: ssh put back"
  t_grep 'services: incomplete: .*new login not confirmed, ssh put back' "$E/out" "$name: incomplete"
  t_grep 'restore run finished' "$E/out" "$name: the run reaches its normal end"
  t_eq "$(ls "$B"/pre-restore/*/hold.log 2>/dev/null | wc -l)" "0" "$name: no hold.log (the terminal is still there)"
  t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "$name: /etc/ssh identical to before the restore"
}
sig_test hold-int INT
sig_test hold-term TERM

# A Ctrl-C while ssh is being restarted (before the hold): the hold asks
# nothing and puts ssh back at once (the queued "ok" is never read); a second
# one, while the revert restarts ssh, does not stop it. The stub signals the
# runner on every `systemctl restart ssh`, so on both.
new_env hold-int-steps --etc
rules 22
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
STUB_SYSTEMCTL_KILL="INT restart ssh" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
t_eq "$RC" "0" "INT during the steps: the run goes on to its end (exit 0, not 130)"
t_nogrep 'type ok once' "$OUT" "INT during the steps: no prompt"
t_nogrep 'new login confirmed' "$OUT" "INT during the steps: the queued ok is not taken"
t_grep 'interrupted \(INT\) before the hold; putting ssh back' "$OUT" "INT during the steps: says so"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "2" "INT during the revert: its ssh restart still runs"
t_grep 'services: ssh restarted on its pre-restore configuration' "$OUT" "INT during the revert: the revert completes"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "INT during the steps: /etc/ssh identical to before the restore"
t_grep 'services: incomplete: .*new login not confirmed, ssh put back' "$OUT" "INT during the steps: incomplete"
t_grep 'restore run finished' "$OUT" "INT during the steps: the run reaches its normal end"
t_nogrep 'FAILED' "$OUT" "INT during the steps: no restart cut short"
# A hangup while ssh is being restarted (before the hold): caught, not exit
# 129; ssh put back, the rest of the run in hold.log.
new_env hold-hup-steps --etc
rules 22
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
STUB_SYSTEMCTL_KILL="HUP restart ssh" STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
log="$(ls "$B"/pre-restore/*/hold.log 2>/dev/null | tail -1)"
cat ${log:+"$log"} /dev/null >> "$ALL"
t_eq "$RC" "0" "HUP during the steps: the run goes on to its end (exit 0, not 129)"
t_grep 'hung up before the hold; putting ssh back' "${log:-/dev/null}" "HUP during the steps: caught, ssh put back (in hold.log)"
t_grep 'restore run finished' "${log:-/dev/null}" "HUP during the steps: the rest of the run is in hold.log"
t_grep 'services: ssh restarted on its pre-restore configuration' "${log:-/dev/null}" \
  "HUP during the steps, and again during the revert: the revert's restart completes"
t_nogrep 'FAILED' "${log:-/dev/null}" "HUP during the steps: no restart cut short"
t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "HUP during the steps: /etc/ssh identical to before the restore"
# A Ctrl-C right after ufw was restarted: ssh is not restarted at all, and the
# hold goes straight to the ufw recovery.
STUB_SYSTEMCTL_KILL="INT restart ufw" STUB_SYSTEMCTL_DISABLED=ufw STUB_SYSTEMCTL_SINCE=$SINCE rr "yes\nok\n" "$ARC" services
t_eq "$RC" "0" "INT after the ufw restart: exit 0"
t_eq "$(grep -c '^systemctl restart ssh$' "$CALLS")" "0" "INT after the ufw restart: ssh not restarted"
t_nogrep 'new login confirmed' "$OUT" "INT after the ufw restart: the queued ok is not taken"
t_grep 'ufw disable' "$OUT" "INT after the ufw restart: the ufw recovery"
t_grep 'services: incomplete: .*new login not confirmed' "$OUT" "INT after the ufw restart: incomplete"
t_nogrep 'FAILED' "$OUT" "INT after the ufw restart: the ufw restart not cut short"

# --- a unit that does not come up fails the check; a missing one is listed -------------

new_env svc-down
rules 22
ARC="$(fx_archive "$E/a")"
STUB_SYSTEMCTL_INACTIVE=fail2ban rr "yes\n" "$ARC" services
t_eq "$RC" "2" "services, a unit stays down: exit 2"
t_nogrep 'the target is as it was' "$OUT" "services, a unit stays down: no as-it-was claim"
t_grep 'services: .*stay as they are' "$OUT" "services, a unit stays down: says the units stay"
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
