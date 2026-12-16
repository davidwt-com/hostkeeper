#!/usr/bin/env bash
# Tests for the etc phase of remote/restore-runner.sh: the allowlist, the
# never-restore paths, the staged (pre-write) and post-write checks with
# rollback, unpackaged systemd units, the docker restart, cross-release mode
# and the SSH reminder. Same harness as test-runner-core.sh: fakeroot, --root
# and --backup-root in a temp dir, stubs first on PATH, answers on stdin.
# Every run names its phase explicitly.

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
STEM="${FX_NAME%.tar.gz}"
N=0

# Every run comes as the operator, alice (SUDO_USER), from CLIENT
# (--client-addr; built at run time, no literal here): the etc phase runs the
# ssh gate's access check on a restored sshd configuration, as services does.
# new_env gives the host her account; fx_root puts her login keys in place.
CLIENT="$(printf '2001:db8::%d' 7)"
export SUDO_USER=alice
RR_ARGS=(--client-addr "$CLIENT")

# new_env <name> [fx_root flags]: fresh target root R and backup root B.
new_env() {
  local name=$1; shift
  E="$T_TMP/$name"
  R="$E/root"
  B="$E/broot"
  fx_root "$R" --etc "$@"
  printf 'alice:x:1000:1000::/home/alice:/bin/bash\n' >> "$R/etc/passwd"
}

# rr <answers> <runner args...>: run the runner as (fake) root with a fresh
# calls.log. STUB_* settings come from the caller's environment. Sets RC, OUT.
# Each env keeps one saved fakeroot state across its runs: on disk fakeroot
# keeps files user-writable (a 0440 file shows as 0640), so only the saved
# state shows the modes the runner set, to a later run or to fr_stat.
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

# section <header> <file>: the indented lines that follow <header> in <file>.
section() {
  awk -v h="$1" 'index($0, h) { on = 1; next } on && /^    / { print; next } on { exit }' "$2"
}

never_state() { (cd "$R" && sha256sum "${FX_ETC_NEVER[@]}"); }

# --- rr_is_pkg_owned: exact matches only --------------------------------------

printf '%s\n' /etc/fail2ban/jail.d/a.local '/etc/x[1].conf' /etc/fail2ban > "$T_TMP/owned.txt"
owned() {
  (
    export PATH="$BIN:$PATH" STUB_OWNED="$T_TMP/owned.txt"
    source "$RUNNER"
    if rr_is_pkg_owned "$1"; then echo owned; else echo free; fi
  )
}
# dpkg-query -S takes its argument as a pattern: these glob-match an owned
# file, but are not themselves owned.
t_eq "$(owned '/etc/fail2ban/jail.d/[ab].local')" "free" "pkg-owned: a [..] name matching another file is not owned"
t_eq "$(owned '/etc/fail2ban/jail.d/*')" "free" "pkg-owned: a * name matching other files is not owned"
t_eq "$(owned '/etc/fail2ban/jail.d/?.local')" "free" "pkg-owned: a ? name matching another file is not owned"
t_eq "$(owned '/etc/x[1].conf')" "owned" "pkg-owned: an owned name holding [ ] is owned"
t_eq "$(owned /etc/fail2ban/jail.d/a.local)" "owned" "pkg-owned: an owned file is owned"
t_eq "$(owned /etc/fail2ban/jail.d)" "free" "pkg-owned: a directory holding owned files is not itself owned"
got="$(
  export PATH="$BIN:$PATH" STUB_OWNED="$T_TMP/owned.txt" STUB_OWNED_MULTI=1
  source "$RUNNER"
  if rr_is_pkg_owned /etc/fail2ban/jail.d/a.local; then echo -n owned; fi
  if ! rr_is_pkg_owned /etc/fail2ban/jail.d/b.local; then echo -n ,free; fi
)"
t_eq "$got" "owned,free" "pkg-owned: 'a, b: <path>' output (several packages) read"

# A dpkg error is neither "owned" nor "not owned": status 2, so callers can
# refuse instead of failing open.
pkg_rc() {
  (
    export PATH="$BIN:$PATH" STUB_OWNED="$T_TMP/owned.txt"
    source "$RUNNER"
    rr_is_pkg_owned "$1"; echo $?
  )
}
t_eq "$(STUB_DPKG_S_RC=2 pkg_rc /etc/fail2ban/jail.local)" "2" "pkg-owned: dpkg-query -S fatal error gives status 2"
t_eq "$(STUB_DPKG_W_RC=2 pkg_rc /etc/fail2ban/jail.local)" "2" "pkg-owned: dpkg-query -W failure gives status 2"
t_eq "$(pkg_rc /etc/fail2ban/jail.local)" "1" "pkg-owned: not owned gives status 1"

# --- a phase without a _list hook has an empty list ----------------------------

got="$(
  source "$RUNNER"
  E="$T_TMP/nolist"; mkdir -p "$E/stage/.work" "$E/root"
  STAGE="$E/stage" WORK="$E/stage/.work" ROOT="$E/root" PRE_DIR="$E/pre"
  rr_run_phase nolist 2>&1
)"
t_eq "$got" "nolist: already done" "a phase with no _list hook: empty list, already done"

# --- normal mode, yes -----------------------------------------------------------

new_env normal
printf '/etc/systemd/system/bar.service\n' > "$E/owned.txt"
never_before="$(never_state)"
ARC="$(fx_archive "$E/a" --etc)"
STUB_OWNED="$E/owned.txt" rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "etc: exit 0"
t_grep 'etc: check ok' "$OUT" "etc: check passes"
PRE="$(ls -d "$B"/pre-restore/*/ 2>/dev/null | tail -1)"

t_eq "$(never_state)" "$never_before" "never-restore paths byte-identical"
diffs="$(section 'differs, not restored:' "$OUT")"
for p in "${FX_ETC_NEVER[@]}"; do
  t_eq "$(grep -c -x "    $p" <<< "$diffs")" "1" "differs, not restored: lists $p"
done
t_eq "$(grep -c -v -E '^    etc/[^ ]+$' <<< "$diffs")" "0" "differs, not restored: paths only"
t_eq "$(grep -c -x '    etc/ssh/sshd_config' <<< "$diffs")" "0" "differs, not restored: restored paths not listed"

t_grep 'archive' "$R/etc/ssh/sshd_config" "restored: sshd_config"
t_file "$R/etc/ssh/sshd_config.d/x.conf" "restored: sshd_config.d/x.conf"
t_grep 'ARCHIVE HOST PRIVATE KEY' "$R/etc/ssh/ssh_host_ed25519_key" "restored: ssh host key"
t_eq "$(fr_stat %a "$R/etc/ssh/ssh_host_ed25519_key")" "600" "restored: ssh host key mode 600"
t_file "$R/etc/ufw/user.rules" "restored: ufw/user.rules (its rules admit the ssh port)"
t_file "$R/etc/ufw/user6.rules" "restored: ufw/user6.rules"
t_nogrep 'ufw config not restored' "$OUT" "etc: ufw rules that admit ssh are not refused"
t_file "$R/etc/fail2ban/jail.local" "restored: fail2ban/jail.local"
t_grep 'archive release' "$R/etc/fail2ban/jail.conf" "normal mode: package-owned jail.conf restored too"
t_file "$R/etc/sudoers.d/90-test" "restored: sudoers.d/90-test"
t_eq "$(fr_stat %a "$R/etc/sudoers.d/90-test")" "440" "restored: sudoers.d/90-test mode 440"
t_file "$R/etc/sudoers.d/README" "host-only sudoers.d file survives"
t_grep '^    etc/sudoers\.d/README$' <(section 'on this host only, not in the archive (review by hand):' "$OUT") \
  "host-only sudoers.d file listed as on this host only"
t_grep '^etc: incomplete: .*etc/sudoers\.d/README' "$OUT" "host-only sudoers.d file: incomplete, naming it"
t_grep 'FRESH HOST PRIVATE KEY' "${PRE}etc/etc/ssh/ssh_host_ed25519_key" "overwritten host key kept in PRE_DIR/etc/"

t_grep '^sshd -t -f .*/etc/ssh/sshd_config$' "$CALLS" "pre-write: sshd -t -f on the staged sshd_config"
t_grep '^visudo -cf .*/etc/sudoers.d/90-test$' "$CALLS" "pre-write: visudo -cf on the staged sudoers.d file"
t_nogrep "^visudo -cf $R/" "$CALLS" "pre-write: checks the staged copy, not the target"
t_grep '^sshd -t$' "$CALLS" "post-write: sshd -t"
t_grep '^visudo -c$' "$CALLS" "post-write: visudo -c"

t_file "$R/etc/systemd/system/foo.service" "unit: unpackaged foo.service restored"
t_grep '^systemctl daemon-reload$' "$CALLS" "unit: systemctl daemon-reload"
t_grep '^systemctl enable foo.service$' "$CALLS" "unit: systemctl enable foo.service"
t_nofile "$R/etc/systemd/system/bar.service" "unit: package-owned bar.service not restored"
t_nogrep 'enable bar.service' "$CALLS" "unit: package-owned bar.service not enabled"
t_nofile "$R/etc/systemd/system/sshd.service" "unit: alias link is not a unit, not restored"
t_grep 'archive release copy' "$R/etc/systemd/system/ssh.service" \
  "normal mode: a copy of a packaged unit in /etc is restored (same release)"
t_nofile "$R/etc/systemd/system/multi-user.target.wants" "unit: .wants links not copied (enable makes them)"

t_grep '^systemctl restart docker$' "$CALLS" "docker: daemon.json changed, docker restarted"
t_file "$R/etc/docker/daemon.json" "docker: daemon.json restored"

t_nogrep 'open a second session' "$OUT" "ssh: no login reminder at etc time (sshd is not restarted here)"
t_grep 'services phase restarts sshd' "$OUT" "ssh: says the login check comes with the services phase"
t_grep '^etc: do NOT reboot or restart ssh until the services phase has run' "$OUT" \
  "ssh: says not to reboot or restart ssh before services"
t_grep "^sshd -T -C user=alice,host=$CLIENT,addr=$CLIENT\$" "$CALLS" \
  "ssh: the gate evaluates the written configuration for her login"
t_nogrep 'refused: etc/ssh' "$OUT" "ssh: a configuration that passes the gate is not refused"
t_grep '^ *ssh-keygen -R <host>$' "$OUT" "ssh: known_hosts instruction printed"
t_nogrep '^ssh-keygen' "$CALLS" "ssh: ssh-keygen never run"

# Again: nothing left to change.
ARC="$(fx_archive "$E/a2" --etc)"
STUB_OWNED="$E/owned.txt" rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "etc again: exit 0"
# The host-only sudoers.d/README keeps the phase incomplete (listed above).
t_grep '^etc: incomplete: on this host only and still in force: etc/sudoers\.d/README \(refused above\); nothing else to change$' \
  "$OUT" "etc again: nothing else to change (incomplete only for the host-only file)"
t_nogrep 'apply this phase' "$OUT" "etc again: no prompt"

# --- daemon.json unchanged: no docker restart -------------------------------------

new_env samedocker
_fx_file "$R/etc/docker/daemon.json" 644 "$FX_ETC_DAEMON_JSON"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "same daemon.json: exit 0"
t_grep 'etc: check ok' "$OUT" "same daemon.json: phase applied"
t_nogrep 'restart docker' "$CALLS" "same daemon.json: docker not restarted"

# --- a host without a running docker: no restart, the phase stays applied --------

new_env nodocker
ARC="$(fx_archive "$E/a" --etc)"
STUB_SYSTEMCTL_INACTIVE=docker rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "no docker: exit 0"
t_grep '^etc: (done|incomplete: on this host only and still in force: etc/sudoers\.d/README \(refused above\); the rest applied)' \
  "$OUT" "no docker: phase applied (incomplete only for the host-only file)"
t_nogrep '^systemctl restart docker$' "$CALLS" "no docker: docker not restarted"
t_grep 'docker is not running' "$OUT" "no docker: says daemon.json waits for docker to start"
t_file "$R/etc/docker/daemon.json" "no docker: daemon.json stays applied"
t_grep 'archive' "$R/etc/ssh/sshd_config" "no docker: the rest stays applied"
t_nogrep 'rolled back' "$OUT" "no docker: nothing rolled back"

# --- ufw: restored rules that would not admit ssh are not written ---------------------
#
# Written to disk, they would be loaded by a reboot or a ufw reload before the
# services phase checks them: the etc phase evaluates the same gate first.

# sshd listens on 2222 here; the archive's rules admit only 22. ufw is not
# installed on this host yet (the fixture has no etc/ufw), so nothing drops
# sshd and the restored ssh config passes the etc-time firewall check.
new_env ufw-deny
ARC="$(fx_archive "$E/a" --etc)"
STUB_SYSTEMCTL_NOUNIT=ufw STUB_SS_PORTS=2222 STUB_SSHD_PORT=2222 rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "ufw gate fails: exit 0 (the rest applied)"
t_grep 'warn: ufw rules do not allow ssh port 2222' "$OUT" "ufw gate fails: the gate's warning"
t_grep '^  refused: etc/ufw/user\.rules \(' "$OUT" "ufw gate fails: user.rules listed as refused"
t_grep '^  refused: etc/ufw/user6\.rules \(' "$OUT" "ufw gate fails: user6.rules listed as refused"
t_nogrep '^  [>c.][^ ]* etc/ufw' "$OUT" "ufw gate fails: no ufw path in the itemized changes"
t_nofile "$R/etc/ufw" "ufw gate fails: nothing written under etc/ufw"
t_grep 'archive' "$R/etc/ssh/sshd_config" "ufw gate fails: the rest of etc is restored"
t_grep '^etc: incomplete: ufw config not restored' "$OUT" "ufw gate fails: incomplete"
t_nogrep "$FX_SENTINEL" "$OUT" "ufw gate fails: no file contents"

# The restored sshd_config moves sshd to 2222 (it listens on 22 now): the
# rules must admit the staged port too, as sshd would after a reboot.
new_env ufw-staged-port
mkdir -p "$E/ov/etc/ssh"
printf 'Port 2222\n' > "$E/ov/etc/ssh/sshd_config"
ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
rr "yes\n" "$ARC" etc
t_grep 'warn: ufw rules do not allow ssh port 2222' "$OUT" "ufw gate, staged port: the staged sshd_config's port counts"
t_nofile "$R/etc/ufw/user.rules" "ufw gate, staged port: user.rules not written"

# ufw files that are already as the archive has them change nothing: no gate,
# so a host whose own rules the gate would not accept does not stay incomplete.
new_env ufw-same
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
t_file "$R/etc/ufw/user.rules" "ufw unchanged: first run restores the rules (they admit 22)"
ARC="$B/host/$FX_NAME"
STUB_SS_PORTS=2222 STUB_SSHD_PORT=2222 rr "yes\n" "$ARC" etc
t_nogrep 'warn: ufw' "$OUT" "ufw unchanged: the gate is not run"
t_nogrep 'ufw config not restored' "$OUT" "ufw unchanged: not incomplete for ufw"

# The ports cannot be determined: refused (fails closed).
new_env ufw-noports
ARC="$(fx_archive "$E/a" --etc)"
STUB_SS_FAIL=1 rr "yes\n" "$ARC" etc
t_grep 'could not tell which ports sshd uses' "$OUT" "ufw gate, ports unknown: says so"
t_nofile "$R/etc/ufw" "ufw gate, ports unknown: nothing written under etc/ufw"

# --- ufw: before/after rules are restored only when identical to the host's -------
#
# They run around the user rules (before.rules ahead of them), and a drop or a
# jump there can shut ssh out without naming its port, which the gate cannot
# tell from the stock rules. So the archive's copy is written only when it is
# byte-identical to the host's; otherwise it is refused, and the gate reads
# the host's own copy with the archive's user rules.

BADDR="$(printf '%d.%d.%d.%d' 198 51 100 7)"
HOST_BEFORE='-A ufw-before-input -i lo -j ACCEPT'
for case in "source-only|-A ufw-before-input ! -s $BADDR -j DROP" \
            "portless-drop|-A ufw-before-input -p tcp -j DROP" \
            "jump|-A ufw-before-input -j my-chain"; do
  lb="ufw before.rules (${case%%|*})"
  new_env "ufw-before-${case%%|*}"
  _fx_file "$R/etc/ufw/before.rules" 640 "$HOST_BEFORE"
  host0="$(sha256sum < "$R/etc/ufw/before.rules")"
  mkdir -p "$E/ov/etc/ufw"
  _fx_file "$E/ov/etc/ufw/before.rules" 640 "${case#*|}"
  ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
  rr "yes\n" "$ARC" etc
  t_eq "$RC" "0" "$lb: exit 0"
  t_eq "$(sha256sum < "$R/etc/ufw/before.rules")" "$host0" "$lb: the host's before.rules stays"
  t_grep '^  refused: etc/ufw/before\.rules \(differs from this host' "$OUT" "$lb: listed as refused"
  t_nogrep '^  [>c.][^ ]* etc/ufw/before\.rules$' "$OUT" "$lb: not among the changes"
  t_eq "$(grep -c 'etc/ufw/before\.rules' <(section 'differs, not restored:' "$OUT"))" "0" "$lb: not listed twice"
  t_grep '^etc: incomplete: .*ufw before/after files not restored' "$OUT" "$lb: incomplete"
  t_file "$R/etc/ufw/user.rules" "$lb: user.rules restored (the gate passes with the host's before.rules)"
  t_nogrep "$FX_SENTINEL" "$OUT" "$lb: no file contents"
done

# Byte-identical (only the mode differs): written, as before.
new_env ufw-before-same
_fx_file "$R/etc/ufw/before.rules" 640 "$HOST_BEFORE"
mkdir -p "$E/ov/etc/ufw"
_fx_file "$E/ov/etc/ufw/before.rules" 600 "$HOST_BEFORE"
ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
rr "yes\n" "$ARC" etc
t_grep '^  \.f[^ ]* etc/ufw/before\.rules$' "$OUT" "ufw before.rules identical: among the changes (attributes only)"
t_eq "$(fr_stat %a "$R/etc/ufw/before.rules")" "600" "ufw before.rules identical: written"
t_nogrep 'refused: etc/ufw' "$OUT" "ufw before.rules identical: nothing of ufw refused"
t_nogrep 'ufw before/after files not restored' "$OUT" "ufw before.rules identical: not incomplete for it"

# The host has none: the archive's cannot be compared, so it is refused too.
new_env ufw-before-nohost
mkdir -p "$E/ov/etc/ufw"
_fx_file "$E/ov/etc/ufw/after6.rules" 640 "-A ufw6-after-input -j DROP"
ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
rr "yes\n" "$ARC" etc
t_nofile "$R/etc/ufw/after6.rules" "ufw after6.rules the host lacks: not written"
t_grep '^  refused: etc/ufw/after6\.rules \(' "$OUT" "ufw after6.rules the host lacks: listed as refused"

# ufw-init runs before.init and after.init (when executable) at every ufw
# start and boot: shell scripts that can add any rule, so the same rule.
for n in before after; do
  new_env "ufw-$n-init"
  _fx_file "$R/etc/ufw/$n.init" 640 '#!/bin/sh'
  host0="$(sha256sum < "$R/etc/ufw/$n.init")"
  mkdir -p "$E/ov/etc/ufw"
  _fx_file "$E/ov/etc/ufw/$n.init" 750 "#!/bin/sh
iptables -I INPUT -p tcp -j DROP"
  ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
  rr "yes\n" "$ARC" etc
  t_eq "$(sha256sum < "$R/etc/ufw/$n.init")" "$host0" "ufw $n.init that differs: the host's stays"
  t_grep "^  refused: etc/ufw/$n\\.init \\(differs from this host" "$OUT" "ufw $n.init that differs: listed as refused"
  t_grep '^etc: incomplete: .*ufw before/after files not restored' "$OUT" "ufw $n.init that differs: incomplete"
done
# The host lacks it: refused, not written.
new_env ufw-init-nohost
mkdir -p "$E/ov/etc/ufw"
_fx_file "$E/ov/etc/ufw/before.init" 750 '#!/bin/sh'
ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
rr "yes\n" "$ARC" etc
t_nofile "$R/etc/ufw/before.init" "ufw before.init the host lacks: not written"
t_grep '^  refused: etc/ufw/before\.init \(' "$OUT" "ufw before.init the host lacks: listed as refused"
# Identical bytes: written (its mode with it).
new_env ufw-init-same
_fx_file "$R/etc/ufw/after.init" 640 '#!/bin/sh'
mkdir -p "$E/ov/etc/ufw"
_fx_file "$E/ov/etc/ufw/after.init" 600 '#!/bin/sh'
ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
rr "yes\n" "$ARC" etc
t_eq "$(fr_stat %a "$R/etc/ufw/after.init")" "600" "ufw after.init identical: written"
t_nogrep 'refused: etc/ufw' "$OUT" "ufw after.init identical: nothing of ufw refused"
# The archive lacks it: the host's stays, nothing refused for it.
new_env ufw-init-noarch
_fx_file "$R/etc/ufw/before.init" 640 '#!/bin/sh'
host0="$(sha256sum < "$R/etc/ufw/before.init")"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
t_eq "$(sha256sum < "$R/etc/ufw/before.init")" "$host0" "ufw before.init not in the archive: the host's stays"
t_nogrep 'refused: etc/ufw/before\.init' "$OUT" "ufw before.init not in the archive: not refused"

# --- files only the host has, in the allowlisted directories ------------------------
#
# rsync never deletes, so a file the fresh host has and the archive lacks stays
# in force unseen: in sshd_config.d/ a cloud image's drop-in overrides the
# restored sshd_config, in sudoers.d/ its default user's rule survives. Each
# is listed (paths only, never deleted); in those two the phase is incomplete.

HOSTONLY_H='on this host only, not in the archive (review by hand):'
new_env hostonly
_fx_file "$R/etc/ssh/sshd_config.d/50-x.conf" 644 'PasswordAuthentication yes'
_fx_file "$R/etc/sudoers.d/90-x" 440 'clouduser ALL=(ALL) NOPASSWD: ALL'
h0="$(cd "$R" && sha256sum etc/ssh/sshd_config.d/50-x.conf etc/sudoers.d/90-x)"
ARC="$(fx_archive "$E/a" --etc)"
rr "" "$ARC" etc
listed="$(section "$HOSTONLY_H" "$OUT")"
t_grep '^    etc/ssh/sshd_config\.d/50-x\.conf$' <(printf '%s\n' "$listed") "host-only, preview: the sshd drop-in listed"
t_grep '^    etc/sudoers\.d/90-x$' <(printf '%s\n' "$listed") "host-only, preview: the sudoers.d file listed"
rr "yes\n" "$B/host/$FX_NAME" etc
t_eq "$RC" "0" "host-only: exit 0"
t_eq "$(grep -c -x -F "  $HOSTONLY_H" "$OUT")" "2" "host-only: listed in the preview and again after the apply"
t_grep '^etc: incomplete: .*etc/ssh/sshd_config\.d/50-x\.conf' "$OUT" "host-only: incomplete, naming the sshd drop-in"
t_grep '^etc: incomplete: .*etc/sudoers\.d/90-x' "$OUT" "host-only: incomplete, naming the sudoers.d file"
t_eq "$(cd "$R" && sha256sum etc/ssh/sshd_config.d/50-x.conf etc/sudoers.d/90-x)" "$h0" "host-only: both untouched"
t_grep 'archive' "$R/etc/ssh/sshd_config" "host-only: the rest restored"
t_nogrep "$FX_SENTINEL" "$OUT" "host-only: no file contents"
t_eq "$(section 'differs, not restored:' "$OUT" | grep -c -E '50-x|90-x')" "0" "host-only: not under differs, not restored"

# In fail2ban/ (and ufw/, cron.d/): listed, but not a reason to be incomplete.
new_env hostonly-f2b
rm -f "$R/etc/sudoers.d/README"
_fx_file "$R/etc/fail2ban/jail.d/host.local" 644 '[sshd] bantime = 1h'
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
t_grep '^    etc/fail2ban/jail\.d/host\.local$' <(section "$HOSTONLY_H" "$OUT") "host-only fail2ban: listed"
t_file "$R/etc/fail2ban/jail.d/host.local" "host-only fail2ban: untouched"
t_nogrep 'incomplete' "$OUT" "host-only fail2ban: not incomplete for it"
t_grep '^etc: done' "$OUT" "host-only fail2ban: done"

# --- ssh: the configuration as written must pass the services phase's gate --------
#
# A reboot, or a package upgrade restarting ssh, before services would start
# sshd on it with no gate and no hold. So etc runs the same gate on the files
# as written (sshd -T reads them), and when it refuses puts this run's
# etc/ssh paths back, lists them, and ends incomplete; the rest stays.

LADDR="$(printf '2001:db8::%d' 5)"
# ssh_overlay <line>: an archive whose sshd_config also holds <line>.
ssh_overlay() {
  mkdir -p "$E/ov/etc/ssh"
  _fx_file "$E/ov/etc/ssh/sshd_config" 644 "$1
Include /etc/ssh/sshd_config.d/*.conf # archive"
  ARC="$(fx_archive "$E/a" --etc --overlay "$E/ov")"
}
# ssh_refused <label>: etc/ssh as before the phase, the rest restored, incomplete.
ssh_refused() {
  t_eq "$RC" "0" "$1: exit 0 (the rest applied)"
  t_eq "$(tree_state "$R/etc/ssh")" "$ssh0" "$1: etc/ssh as it was before the phase"
  t_grep '^  refused: etc/ssh/sshd_config \(' "$OUT" "$1: sshd_config listed as refused"
  t_grep '^  refused: etc/ssh/ssh_host_ed25519_key \(' "$OUT" "$1: the host key listed as refused"
  t_grep '^etc: incomplete: .*ssh config not restored' "$OUT" "$1: incomplete, naming ssh"
  t_grep 'enabled' "$R/etc/fail2ban/jail.local" "$1: other etc paths restored (fail2ban)"
  t_file "$R/etc/sudoers.d/90-test" "$1: other etc paths restored (sudoers.d)"
  t_grep '^etc: check ok' "$OUT" "$1: the check passed"
  t_nogrep 'do NOT reboot' "$OUT" "$1: no reboot warning (ssh is as it was)"
  t_nogrep 'old SSH host keys are back' "$OUT" "$1: no host-key line (the fresh keys stay)"
  t_nogrep "$FX_SENTINEL" "$OUT" "$1: no file contents"
}

# A ListenAddress this host does not have (the old host's address).
new_env ssh-listen
ssh0="$(tree_state "$R/etc/ssh")"
ssh_overlay "ListenAddress $LADDR"
STUB_SSHD_FROM_FILES=1 rr "yes\n" "$ARC" etc
ssh_refused "ssh gate, ListenAddress not local"
t_grep "ListenAddress $LADDR is not an address of this host" "$OUT" "ssh gate, ListenAddress not local: says why"
# Once the host has that address, the same archive restores.
STUB_SSHD_FROM_FILES=1 STUB_IP_ADDRS="$LADDR" rr "yes\n" "$B/host/$FX_NAME" etc
t_grep "ListenAddress $LADDR" "$R/etc/ssh/sshd_config" "ssh gate, address now local: sshd_config restored"
t_nogrep 'refused: etc/ssh' "$OUT" "ssh gate, address now local: nothing refused"
t_grep '^etc: do NOT reboot or restart ssh' "$OUT" "ssh gate, address now local: the reboot warning"

# AllowUsers without the operator.
new_env ssh-allowusers
ssh0="$(tree_state "$R/etc/ssh")"
ssh_overlay "AllowUsers bob"
STUB_SSHD_FROM_FILES=1 rr "yes\n" "$ARC" etc
ssh_refused "ssh gate, AllowUsers without her"
t_grep 'allowusers does not admit alice' "$OUT" "ssh gate, AllowUsers without her: says why"

# The firewall half of the services gate too: the archive moves sshd to 2222,
# its ufw rules (22 only) are refused, and this host's active ufw admits 22
# only. sshd restarted on the written config would sit behind a firewall
# that drops it, so etc/ssh goes back.
new_env ssh-fw
mkdir -p "$R/etc/ufw"
printf '*filter\n-A ufw-user-input -p tcp --dport 22 -j ACCEPT\nCOMMIT\n' > "$R/etc/ufw/user.rules"
sed 's/ufw-user-/ufw6-user-/' "$R/etc/ufw/user.rules" > "$R/etc/ufw/user6.rules"
ufw0="$(tree_state "$R/etc/ufw")"
ssh0="$(tree_state "$R/etc/ssh")"
ssh_overlay "Port 2222"
STUB_SSHD_PORT_WHEN="Port 2222 2222" rr "yes\n" "$ARC" etc
ssh_refused "ssh gate, active ufw drops the restored port"
t_grep '^  refused: etc/ufw/user\.rules \(' "$OUT" "ssh gate, active ufw drops the restored port: the archive's ufw refused first"
t_eq "$(tree_state "$R/etc/ufw")" "$ufw0" "ssh gate, active ufw drops the restored port: this host's ufw stays"
t_grep '^etc: incomplete: .*ssh config not restored: ufw is active and its rules on disk do not admit port 2222' "$OUT" \
  "ssh gate, active ufw drops the restored port: incomplete, with the firewall reason"
# The same with ufw not active: nothing drops 2222, so the config stays.
new_env ssh-fw-off
ssh_overlay "Port 2222"
STUB_SYSTEMCTL_INACTIVE=ufw STUB_SSHD_PORT_WHEN="Port 2222 2222" rr "yes\n" "$ARC" etc
t_grep 'Port 2222' "$R/etc/ssh/sshd_config" "ssh gate, ufw not active: the restored sshd_config stays"
t_nogrep 'refused: etc/ssh' "$OUT" "ssh gate, ufw not active: nothing of ssh refused"

# Her keys file is not there yet (a path the home or root phase restores):
# refused, and told to run those phases, then etc again.
new_env ssh-keys-later
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
STUB_SSHD_AKF=".ssh/keys_from_the_archive" rr "yes\n" "$ARC" etc
ssh_refused "ssh gate, keys file not there yet"
t_grep 'no AuthorizedKeysFile it names for alice holds a key here' "$OUT" "ssh gate, keys file not there yet: says why"
t_grep 'run the home and root phases first, then run etc again' "$OUT" \
  "ssh gate, keys file not there yet: says to run home/root, then etc again"

# No --client-addr: the access check cannot run, so it fails closed.
new_env ssh-noaddr
ssh0="$(tree_state "$R/etc/ssh")"
ARC="$(fx_archive "$E/a" --etc)"
RR_ARGS=()
rr "yes\n" "$ARC" etc
RR_ARGS=(--client-addr "$CLIENT")
ssh_refused "ssh gate, no client address"
t_grep 'no client address' "$OUT" "ssh gate, no client address: says why"
t_nogrep 'run the home and root phases' "$OUT" "ssh gate, no client address: no home/root advice (another reason)"

# --- dpkg cannot answer: refuse before any write ------------------------------------

for v in S W; do
  new_env "dpkgfail-$v" --codename forky
  before="$(tree_state "$R")"
  ARC="$(fx_archive "$E/a" --etc --codename trixie)"
  if [[ $v == S ]]; then STUB_DPKG_S_RC=2 rr "yes\n" "$ARC" etc; else STUB_DPKG_W_RC=2 rr "yes\n" "$ARC" etc; fi
  t_eq "$RC" "1" "dpkg-query -$v fails: exit 1 (refused, nothing written)"
  t_grep 'package-owned' "$OUT" "dpkg-query -$v fails: says ownership could not be checked"
  t_nogrep 'apply this phase' "$OUT" "dpkg-query -$v fails: refused before the prompt"
  t_eq "$(tree_state "$R")" "$before" "dpkg-query -$v fails: target unchanged"
  t_eq "$(ls -d "$B"/pre-restore/*/etc 2>/dev/null | wc -l)" "0" "dpkg-query -$v fails: nothing written"
done

# --- staged-file check fails: nothing written -------------------------------------

new_env precheck
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --etc)"
STUB_SUDOCHK_PRE_RC=1 rr "yes\n" "$ARC" etc
t_eq "$RC" "1" "staged check fails: exit 1 (refused, nothing written)"
t_grep 'visudo -cf' "$OUT" "staged check fails: says which check"
t_eq "$(tree_state "$R")" "$before" "staged check fails: target unchanged"
t_eq "$(ls -d "$B"/pre-restore/*/etc 2>/dev/null | wc -l)" "0" "staged check fails: nothing written (no PRE_DIR/etc/)"
t_nogrep '^sshd -t$' "$CALLS" "staged check fails: no post-write check"
t_nofile "$B/restore/$STEM" "staged check fails: staging tree removed"

new_env precheck-sshd
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --etc)"
STUB_SSHD_PRE_RC=1 rr "yes\n" "$ARC" etc
t_eq "$RC" "1" "staged sshd_config fails: exit 1 (refused, nothing written)"
t_eq "$(tree_state "$R")" "$before" "staged sshd_config fails: target unchanged"

# --- post-write check fails: rolled back ------------------------------------------

new_env postcheck
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --etc)"
STUB_SSHD_POST_RC=1 rr "yes\n" "$ARC" etc
PRE="$(ls -d "$B"/pre-restore/*/ 2>/dev/null | tail -1)"
t_eq "$RC" "2" "post-write check fails: exit 2"
t_grep 'etc/ssh/sshd_config' "${PRE}etc.log" "post-write check fails: the apply really happened"
t_grep 'sshd -t' "$OUT" "post-write check fails: says which check"
t_grep 'etc: rolled back; the target is as it was before this phase' "$OUT" "post-write check fails: says so (file-only rollback)"
t_eq "$(tree_state "$R")" "$before" "post-write check fails: target identical to before the phase"
t_nogrep '^systemctl' "$CALLS" "post-write check fails: no unit or docker actions"

new_env postcheck-sudo
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --etc)"
STUB_SUDOCHK_POST_RC=1 rr "yes\n" "$ARC" etc
t_eq "$RC" "2" "post-write sudo rules check fails: exit 2"
t_eq "$(tree_state "$R")" "$before" "post-write sudo rules check fails: target identical"

# --- a post-apply step fails: rolled back, services brought back in line -----------

new_env after
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --etc)"
STUB_SYSTEMCTL_LINKS=1 STUB_SYSTEMCTL_FAIL="restart docker" rr "yes\n" "$ARC" etc
t_eq "$RC" "2" "docker restart fails: exit 2"
t_grep '^systemctl enable foo.service$' "$CALLS" "docker restart fails: the unit had been enabled"
t_grep 'restart docker' "$OUT" "docker restart fails: says which step"
t_grep 'rolled back the files, but the step after them FAILED' "$OUT" "docker restart fails: files rolled back, docker's restart on them failed"
t_eq "$(tree_state "$R")" "$before" "docker restart fails: target identical (enable links removed too)"
t_eq "$(grep -c '^systemctl restart docker$' "$CALLS")" "2" "docker restart fails: docker restarted again on the old daemon.json"
t_eq "$(tail -2 "$CALLS" | head -1)" "systemctl daemon-reload" "docker restart fails: daemon-reload after the rollback"
# The stub fails that restart too, so docker is not back on the old file:
# no "as it was".
t_nogrep 'the target is as it was' "$OUT" "docker restart fails: no as-it-was claim while docker is down"
t_nogrep 'open a second session' "$OUT" "docker restart fails: no success reminder"

# --- cross-release mode -------------------------------------------------------------

new_env cross --codename forky
printf '%s\n' /etc/fail2ban/jail.conf /etc/ufw/user.rules > "$E/owned.txt"
# Same bytes as the archive's copy, different mode (archive 640): a package
# file must not even be re-moded in cross mode.
_fx_file "$R/etc/ufw/user.rules" 644 '-A ufw-user-input -p tcp --dport 22 -j ACCEPT'
ARC="$(fx_archive "$E/a" --etc --codename trixie)"
STUB_OWNED="$E/owned.txt" rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "cross: exit 0"
t_grep '^mode: cross;' "$OUT" "cross: cross mode"
t_grep 'new release' "$R/etc/fail2ban/jail.conf" "cross: package-owned jail.conf unchanged"
t_file "$R/etc/fail2ban/jail.local" "cross: operator's jail.local restored"
t_grep 'archive' "$R/etc/ssh/sshd_config" "cross: unowned sshd_config restored"
t_eq "$(fr_stat %a "$R/etc/ufw/user.rules")" "644" "cross: same-content package file keeps its mode"
t_nofile "$R/etc/systemd/system/ssh.service" "cross: old copy of a packaged unit not restored"
review="$(section 'review by hand:' "$OUT")"
t_eq "$review" "    etc/fail2ban/jail.conf
    etc/systemd/system/ssh.service
    etc/ufw/user.rules" "cross: package-owned paths and packaged-unit copies (paths only) under review by hand"
t_eq "$(section 'differs, not restored:' "$OUT" | grep -c -x '    etc/fail2ban/jail.conf')" "0" \
  "cross: a review path is not listed twice"
t_grep '^sshd -t$' "$CALLS" "cross: post-write checks still run"

# --- cross-release mode: ucf-managed files count as package-owned ------------------
#
# openssh-server installs sshd_config through ucf, not as a dpkg conffile, so
# dpkg-query does not know it; ucf's registry (var/lib/ucf/registry under the
# target, "<package> <path>" per line) does. Found by the container test.

new_env cross-ucf --codename forky
: > "$E/owned.txt"
mkdir -p "$R/var/lib/ucf"
printf 'openssh-server \t /etc/ssh/sshd_config\nother-pkg \t /etc/other.conf\n' > "$R/var/lib/ucf/registry"
ARC="$(fx_archive "$E/a" --etc --codename trixie)"
STUB_OWNED="$E/owned.txt" rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "cross, ucf: exit 0"
t_grep 'fresh' "$R/etc/ssh/sshd_config" "cross, ucf: the ucf-managed sshd_config is not overwritten"
t_grep '^    etc/ssh/sshd_config$' <(section 'review by hand:' "$OUT") "cross, ucf: sshd_config is listed under review by hand"
t_file "$R/etc/ssh/sshd_config.d/x.conf" "cross, ucf: the drop-in beside it (not registered) is restored"
t_nogrep '^sshd -t -f ' "$CALLS" "cross, ucf: no staged sshd_config to check, as it is not restored"

# A registry that is there but cannot be read: refused, as when dpkg fails.
new_env cross-ucf-bad --codename forky
: > "$E/owned.txt"
mkdir -p "$R/var/lib/ucf/registry"
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --etc --codename trixie)"
STUB_OWNED="$E/owned.txt" rr "yes\n" "$ARC" etc
t_eq "$RC" "1" "cross, unreadable ucf registry: exit 1 (refused, nothing written)"
t_grep 'dpkg or ucf could not say whether /etc/.* is package-owned' "$OUT" "cross, unreadable ucf registry: says why"
t_eq "$(tree_state "$R")" "$before" "cross, unreadable ucf registry: nothing written"

# Normal mode never consults ucf: same release, sshd_config restored.
new_env normal-ucf
mkdir -p "$R/var/lib/ucf"
printf 'openssh-server \t /etc/ssh/sshd_config\n' > "$R/var/lib/ucf/registry"
ARC="$(fx_archive "$E/a" --etc)"
rr "yes\n" "$ARC" etc
t_eq "$RC" "0" "normal, ucf: exit 0"
t_grep 'archive' "$R/etc/ssh/sshd_config" "normal, ucf: sshd_config restored (same release)"

# --- no content leaks ------------------------------------------------------------

t_nogrep "$FX_SENTINEL" "$ALL" "no run printed file contents"
t_nogrep 'PRIVATE KEY' "$ALL" "no run printed a host key"

t_done
